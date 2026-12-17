import 'package:z3nf113/l10n/generated/app_localizations.dart';

import 'dart:io';
import 'dart:async';
import 'dart:collection';
import 'dart:isolate';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:z3nf113/services/webdav_debug_log.dart';
import 'package:z3nf113/services/build_trigger_counter.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import '../models/file_item_model.dart';
import '../models/folder_tab_model.dart';
import '../models/file_filter_type.dart';
import '../models/category_filter_type.dart';
import 'media_provider.dart';
import 'package:mime/mime.dart';
// Zip:// entry browse with light index (pure data, do not bring Archive objects back to master isolate).
import '../models/archive_index.dart';
import '../ui/screens/image_viewer_screen.dart';
import '../ui/screens/video_player/video_player_screen.dart';
import '../ui/screens/audio_player/audio_player_screen.dart';
import '../ui/screens/text_editor_screen.dart';
import '../ui/screens/document_viewer_screen.dart';
import '../ui/screens/database_reader_screen.dart';
import '../services/archive_service.dart';
import '../services/apk_installer_service.dart';
import '../services/crypt_auto_encrypt_service.dart';
import '../ui/widgets/extract_archive_dialog.dart';
import '../core/utils.dart';
import '../core/restricted_path_variant.dart';
import '../core/file_name_validation.dart';
import '../services/preferences_service.dart';
import '../services/system_font_service.dart';
import '../services/app_manager_service.dart';
import '../services/category_sync_service.dart';
import '../models/custom_shortcut_model.dart';
import '../services/root_shizuku_service.dart';
import '../services/recycle_bin_service.dart';
import 'package:on_audio_query/on_audio_query.dart';
import '../ui/widgets/open_with_sheet.dart';
import '../ui/widgets/pick_file_type_sheet.dart';
import '../ui/widgets/conflict_dialog.dart';
import '../ui/widgets/file_action_dialogs.dart';
import '../ui/widgets/file_operation_progress_dialog.dart';
import '../ui/widgets/progress_overlay.dart';
import '../services/background_archive_service.dart';
import '../services/pin_service.dart';
import '../models/network_connection_model.dart';
import '../services/remote/remote_client.dart';
import '../services/remote/remote_media_playlist.dart';
import '../services/remote/remote_session_recovery.dart';
import '../services/crypt/crypt.dart';
import '../services/remote/lan_client.dart';
import '../services/remote_streaming_service.dart';
import '../services/network_connections_service.dart';
import '../core/navigator_key.dart';
import '../ui/screens/vault_session_unlock_dialog.dart';

enum FileSortType {
  nameAsc,
  nameDesc,
  dateNewest,
  dateOldest,
  sizeLargest,
  sizeSmallest,
  type,
}

/// Scope of multi-tab behavior.
///
/// In dual-window (split-screen) mode, the left and right panes each display one tab, so
/// multi-tab behavior differs between dual-window and single-window mode. Users can therefore
/// choose the scope in settings:
/// * [singleOnly] enabled only in single-window mode
/// * [splitOnly] enabled only in dual-window mode
/// * [all] enabled in both single-window and dual-window mode
enum MultiTabPaneMode {
  singleOnly,
  splitOnly,
  all,
}

/// Pure data structures for concurrent multi-file uploads (library-private classes).
/// Kept at the top level so they cannot be accidentally placed inside a method, which would
/// cause a "class declaration inside a method" parse error, and so upload logic in
/// [FileManagerProvider] can reference them directly.

/// Descriptor for a single file to upload (flattened; no nested directory structure).
///
/// A non-empty [stagedPath] means the file came from a restricted directory and was staged
/// into the app cache through a shell; [runUploadJobs] cleans it up after the upload completes
/// (matching the old try/finally behavior).
/// [srcPath]/[isCut]/[bypassUseRoot] are used only to delete the local source after a
/// successful upload in cut mode.
class _UploadJob {
  const _UploadJob({
    required this.name,
    required this.localPath,
    required this.remotePath,
    required this.size,
    this.stagedPath,
    this.srcPath,
    this.isCut = false,
    this.bypassUseRoot,
  });
  final String name;
  final String localPath;
  final String remotePath;
  final int size;
  final String? stagedPath;
  final String? srcPath;
  final bool isCut;
  final bool? bypassUseRoot;
}

/// Local sources to delete after a successful cut-mode upload (top-level entries may be
/// deleted only after concurrent uploads finish, so they are collected first).
class _CutItem {
  const _CutItem({
    required this.srcPath,
    required this.isDir,
    this.bypassUseRoot,
  });
  final String srcPath;
  final bool isDir;
  final bool? bypassUseRoot;
}

/// Concurrent upload progress aggregator.
///
/// Tracks uploaded bytes for each file independently under a unique [key] (the target remote
/// path). bytesDone = total bytes of completed files + bytes uploaded by all in-flight files,
/// which naturally supports concurrency and prevents same-named files in different
/// directories from overwriting each other (the old implementation keyed by basename, which
/// made the outer progress bar lag).
///
/// The inner progress bar (current file progress) reads the "focus file" — the first
/// in-flight file that has not completed. It advances monotonically and switches only when
/// that file finishes. The old implementation rewrote the inner bar on every callback from
/// any file; with concurrency, 512 KB chunks jumped between files while the displayed name
/// stayed on the first one, causing the "inner bar jumps / name and progress disagree" bug.
class _UploadProgressTracker {
  _UploadProgressTracker(this.totalBytes, this.totalFiles);
  final int totalBytes;
  final int totalFiles;

  /// Preserves insertion order: values.first is the first in-flight file (the focus).
  final LinkedHashMap<String, _UploadFileState> _inFlight = LinkedHashMap();
  int _completedBytes = 0;
  int _completedFiles = 0;

  /// [key] must uniquely identify a file (and its remotePath upload); [name] is display-only.
  void touch(String key, String name, int size, double prog) {
    final p = prog.isFinite ? prog.clamp(0.0, 1.0) : 0.0;
    if (p >= 1.0) {
      final done = _inFlight.remove(key);
      if (done != null) {
        // Use the size recorded at the first settlement to avoid cumulative drift from the
        // echoed size oscillating.
        _completedBytes += done.size;
        _completedFiles++;
      }
      return;
    }
    final state = _inFlight.putIfAbsent(
      key,
      () => _UploadFileState(name: name, size: size),
    );
    state.bytes = (state.size * p).round();
  }

  int get bytesDone =>
      _completedBytes + _inFlight.values.fold(0, (a, s) => a + s.bytes);
  int get filesDone => _completedFiles;
  int get inFlight => _inFlight.length;

  _UploadFileState? get _focus {
    for (final state in _inFlight.values) {
      return state;
    }
    return null;
  }

  /// Focus file: the inner bar reflects only this file, and its name and progress come from
  /// the same file, so they cannot be updated independently.
  String get focusName => _focus?.name ?? '';
  int get focusBytes => _focus?.bytes ?? 0;
  int get focusSize => _focus?.size ?? 0;
}

/// [_UploadProgressTracker] status of individual files in transit.
class _UploadFileState {
  _UploadFileState({required this.name, required this.size});
  final String name;
  final int size;
  int bytes = 0;
}

class StorageVolume {
  final String name;
  final String path;
  final bool isInternal;
  int totalBytes;
  int usedBytes;

  StorageVolume({
    required this.name,
    required this.path,
    required this.isInternal,
    this.totalBytes = 0,
    this.usedBytes = 0,
  });
}

int _calculateDirectorySizeSync(String path) {
  int totalSize = 0;
  try {
    final dir = Directory(path);
    if (dir.existsSync()) {
      final List<FileSystemEntity> entities = dir.listSync(followLinks: false);
      for (final entity in entities) {
        if (entity is File) {
          try {
            totalSize += entity.lengthSync();
          } catch (_) {}
        } else if (entity is Directory) {
          try {
            totalSize += _calculateDirectorySizeSync(entity.path);
          } catch (_) {}
        }
      }
    }
  } catch (_) {}
  return totalSize;
}

/// Reciprocal count of files and total bytes for individual paths (sync realized for isolate call).
/// returns [fileCount, totalBytes].
List<int> _countSinglePathSync(String localPath) {
  final entity = FileSystemEntity.typeSync(localPath);
  if (entity == FileSystemEntityType.directory) {
    int count = 0;
    int bytes = 0;
    try {
      for (final item in Directory(localPath).listSync(followLinks: false)) {
        final r = _countSinglePathSync(item.path);
        count += r[0];
        bytes += r[1];
      }
    } catch (_) {}
    return [count, bytes];
  } else if (entity == FileSystemEntityType.file) {
    try {
      return [1, File(localPath).lengthSync()];
    } catch (_) {
      return [1, 0];
    }
  }
  return [0, 0];
}

/// Top layer function: the number of files and total bytes that will enable compute() to count multiple paths in an independent isolate.
/// Avoid synchronisation of the main thread leading to UI Caden (statistical progress denominator before pasting).
/// returns [fileCount, totalBytes].
List<int> _countLocalFilesAndBytesIsolate(List<String> paths) {
  int count = 0;
  int bytes = 0;
  for (final path in paths) {
    final r = _countSinglePathSync(path);
    count += r[0];
    bytes += r[1];
  }
  return [count, bytes];
}

/// Top layer function: to enumerate sub-trees in standalone isolate and return pure data entries
/// `[path(String), isDir(bool), size(int)]` (size constant 0 for directory).
///
/// The whole tree is synchronised + file-by-file `lengthSync()` if executed in the main isolate,
/// Large directory (up to 10,000 entries x FUSE/SDCardFS High Delay) blocks the UI thread for more than 5 seconds,
/// Directly triggering "Input dispatching timed out".
/// The emulation is pure IO, moved to isolate after which the main threads are only lightly combined with the list.
/// does not contain the root directory itself (consistent with `listSync(recursive: true)` semantic);
/// Single entry list failed silent skip (consistent with original Try/ Catch semantic).
List<List<Object?>> _enumerateDirSubtreeIsolate(String rootPath, bool followLinks) {
  final result = <List<Object?>>[];
  void walk(String dirPath) {
    List<FileSystemEntity> entries;
    try {
      entries = Directory(dirPath).listSync(followLinks: followLinks);
    } catch (_) {
      return;
    }
    for (final e in entries) {
      if (e is Directory) {
        result.add(<Object?>[e.path, true, 0]);
        walk(e.path);
      } else if (e is File) {
        int size = 0;
        try {
          size = e.lengthSync();
        } catch (_) {}
        result.add(<Object?>[e.path, false, size]);
      }
    }
  }

  walk(rootPath);
  return result;
}

/// Top-level helper: runs the whole subtree enumeration on a separate isolate.
///
/// The `Isolate.run` closure must be built here. Written inline in an instance
/// method instead (e.g.
/// `Isolate.run(() => _enumerateDirSubtreeIsolate(srcPath, false))`), the
/// captured local is sent along with its enclosing scope's Context. If any
/// other closure in that scope captures `this` (a ChangeNotifier / State that
/// owns unsendable objects such as ReceivePort, Completer or Element), the
/// spawn fails with `ArgumentError: Illegal argument in isolate message:
/// object is unsendable`. That failure often does not reproduce in debug (JIT)
/// because context allocation differs, but it is guaranteed in release (AOT),
/// where copying or cutting a directory always aborts ("Directory enumerate
/// failed").
Future<List<List<Object?>>> _enumerateDirSubtreeInIsolate(
  String rootPath,
  bool followLinks,
) =>
    Isolate.run(() => _enumerateDirSubtreeIsolate(rootPath, followLinks));

/// Events broadcasted by remote source directory due to changes in operation such as cut/move.
/// Fullscreen [RemoteExplorerScreen] subscription to this event, refresh when the source of the event is connected to itself
/// Current directory, avoids "loss of original file leftover/ page after return". (Remote tab is directly updated by provider.)
class RemoteSourceChanged {
  final NetworkConnectionModel connection;
  final String dir;
  RemoteSourceChanged(this.connection, this.dir);
}

/// A task in the clipboard: a batch of entries from a copy/ cutting operation.
/// Local Tasks Memory [paths]; Remote Tasking [remoteItems]+[remoteConnection].
class ClipboardTask {
  final List<String> paths;
  final bool isCut;
  final String? sourceArchive;
  final List<String>? internalSourcePaths;
  final bool isRemote;
  final List<RemoteFileItem>? remoteItems;
  final NetworkConnectionModel? remoteConnection;
  final DateTime createdAt;

  /// "Retain clipboard contents after pasting" tick: hang on to the task object,
  /// Close and then open the clipboard window to remain; multiple tasks are independent.
  /// Cut tasks paste at all times (the source file has been removed). This field is not valid.
  bool keepAfterPaste;

  ClipboardTask({
    required this.paths,
    required this.isCut,
    this.sourceArchive,
    this.internalSourcePaths,
    this.isRemote = false,
    this.remoteItems,
    this.remoteConnection,
    this.keepAfterPaste = false,
  }) : createdAt = DateTime.now();
}

class FileManagerProvider extends ChangeNotifier {
  @override
  void notifyListeners() {
    // - Diagnosis count (2026-11-27): ** Add only one integer self-increment** and do not change any behavior.
    //
    // Why do you count here: browsing pages are all wrapped in `Consumer<FileManagerProvider>`,
    // So every time notifyListeners reruns the browsing page.
    // This program has 185 notifyListeners calls, and a new version is left in the log.
    // 41-106ms building paragraph -- but the log itself doesn't see who triggered it.
    //
    // The probe (services/tap_latency_probe.dart) carries this count when printing the frame log.
    // Increment, the next log will distinguish directly:
    // - Counting up is the provider notice that the whole page has been redone to narrow the subscription range;
    // - Counting is the result of a rolling/animated build+layout+paint to lower drawing costs.
    // It's the opposite of two causes, so it has to be sorted out.
    BuildTriggerCounter.fileManagerNotifications++;
    super.notifyListeners();
  }

  /// Remote source directory change broadcast: after cutting/moving remote files, notify fullscreen RemoteExplorerScreen refreshing,
  // Avoids "Lost Page After Original File leftover / Return". Remote tab is directly refreshed by provider.
  final StreamController<RemoteSourceChanged> _remoteSourceChangedController =
      StreamController<RemoteSourceChanged>.broadcast();
  Stream<RemoteSourceChanged> get remoteSourceChangedStream =>
      _remoteSourceChangedController.stream;

  FileManagerProvider() {
    _sortType = PreferencesService.getSortType();
    _isGridView = PreferencesService.getIsGridView();
    _iconScale = PreferencesService.getIconScale();
    _itemPaddingMultiplier = PreferencesService.getItemPaddingMultiplier();
    _showHiddenFiles = PreferencesService.getShowHiddenFiles();
    _excludeDotPrefixedFiles = PreferencesService.getExcludeDotPrefixedFiles();
    _autoOpenCreatedFolder = PreferencesService.getAutoOpenCreatedFolder();
    _showFloatingAddButton = PreferencesService.getShowFloatingAddButton();
    _showRemoteCloudBadge = PreferencesService.getShowRemoteCloudBadge();
    _rememberCategoryFilter = PreferencesService.getRememberCategoryFilter();
    // Resume last saved category filter only when "Remember Filter" is on; otherwise each start-up resets to empty (no filter).
    // Repair: Remember when filters are closed, restart still loads the last filtration condition problem.
    _categoryFilter = _rememberCategoryFilter
        ? PreferencesService.getCategoryFilters()
        : <CategoryFilterType>{};
    _categoryFilterVersion++;
    _defaultToBrowseScreen = PreferencesService.getDefaultToBrowseScreen();
    _swipeMode = PreferencesService.getSwipeMode();
    _showFolderFileCount = PreferencesService.getShowFolderFileCount();
    _showBottomActionBar = PreferencesService.getShowBottomActionBar();
    _bottomNavBarEnabled = PreferencesService.getBottomNavBarEnabled();
    _persistentTabBar = PreferencesService.getPersistentTabBar();
    _pinBrowseActionBar = PreferencesService.getPinBrowseActionBar();
    _navBarOpacity = PreferencesService.getNavBarOpacity();
    _showHomeBrowseNav = PreferencesService.getShowHomeBrowseNav();
    _showMediaPreviews = PreferencesService.getShowMediaPreviews();
    // Progress notifier removes minimization status when progress is empty (the field initializer cannot access the example method and therefore assigns value here).
    progressNotifier.onClosed = clearMinimizedProgress;
    _enableMultipleTabs = PreferencesService.getEnableMultipleTabs();
    _multiTabPaneMode = MultiTabPaneMode.values.firstWhere(
      (m) => m.name == PreferencesService.getMultiTabPaneMode(),
      orElse: () => MultiTabPaneMode.all,
    );
    _enableSplitScreen = PreferencesService.getEnableSplitScreen();
    _accentColorOption = PreferencesService.getAccentColor();
    _fontFamilyOption = PreferencesService.getFontFamily();
    _customFontPath = PreferencesService.getCustomFontPath();
    _folderIconOption = PreferencesService.getFolderIconStyle();
    _menuIconStyle = PreferencesService.getMenuIconStyle();
    _pinnedFolderShortcuts = PreferencesService.getPinnedFolderShortcuts();
    _hideNavigationBar = PreferencesService.getHideNavigationBar();
    _skipOpenWithDialog = PreferencesService.getSkipOpenWithDialog();
    _deleteConfirmEnabled = PreferencesService.getDeleteConfirmEnabled();
    _showAddressBar = PreferencesService.getShowAddressBar();
    _amoledMode = PreferencesService.getAmoledMode();
    _showRecentFiles = PreferencesService.getShowRecentFiles();
    _enableFolderHighlight = PreferencesService.getEnableFolderHighlight();
    _folderSortTypes = PreferencesService.getFolderSortTypes();
    _enableDragDrop = PreferencesService.getEnableDragDrop();
    _showDragDropDialog = PreferencesService.getShowDragDropDialog();
    _use24HourFormat = PreferencesService.getUse24HourFormat();
    _dateFormat = PreferencesService.getDateFormat();
    // Sync global time/date format preferences to FileUtils, and formatting functions such as file lists take effect immediately.
    FileUtils.use24HourFormat = _use24HourFormat;
    FileUtils.datePattern = _dateFormat;
    _hideTimeAndDate = PreferencesService.getHideTimeAndDate();
    _showFolderContentsCount = PreferencesService.getShowFolderContentsCount();
    _showFolderSizes = PreferencesService.getShowFolderSizes();
    _adaptiveMultiLineNames = PreferencesService.getAdaptiveMultiLineNames();
    _showActionMenuButtons = PreferencesService.getShowActionMenuButtons();
    _actionMenuDisplayMode = PreferencesService.getActionMenuDisplayMode();
    _activeAppIcon = PreferencesService.getActiveAppIcon();
    // The old version is optional for alternative icons; the aliases and corresponding resources have been removed from this version.
    // If the design value is still sustainable, revert to default and avoid inconsistencies between interface status and actual startup icons.
    if (_activeAppIcon.startsWith('design')) {
      _activeAppIcon = 'default';
      PreferencesService.saveActiveAppIcon('default');
    }
    _hideActionText = PreferencesService.getHideActionText();
    _disableLeftBackGesture = PreferencesService.getDisableLeftBackGesture();
    _rememberLastFolder = PreferencesService.getRememberLastFolder();
    _debugLoggingEnabled = PreferencesService.getDebugLoggingEnabled();
    WebdavDebugLog.enabled = _debugLoggingEnabled;
    _hideNavLabels = PreferencesService.getHideNavLabels();
    _trailingInfoType = PreferencesService.getTrailingInfoType();
    _categoryIconShape = PreferencesService.getCategoryIconShape();
    _categoriesGridColumns = PreferencesService.getCategoriesGridColumns();
    _categoryCardStyle = PreferencesService.getCategoryCardStyle();
    _favorites = PreferencesService.getFavorites();

    // One-time migration: reset PDF (and other documents) default open action to 'native' if it was set to 'external'
    if (!PreferencesService.getPdfResetDone()) {
      const docExts = ['.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx', '.epub', '.odt'];
      for (final ext in docExts) {
        if (PreferencesService.getDefaultOpenAction(ext) == 'external') {
          PreferencesService.saveDefaultOpenAction(ext, 'native');
        }
      }
      PreferencesService.savePdfResetDone();
    }

    // Synchronously load cached storage sizes and pre-populate internal storage volume
    // to prevent any visual delay, shimmer, or refreshing animation on app startup!
    _totalStorageBytes = PreferencesService.getCachedTotalStorage();
    _usedStorageBytes = PreferencesService.getCachedUsedStorage();

    if (_totalStorageBytes > 0) {
      _storageVolumes = [
        StorageVolume(
          name: 'Internal Storage',
          path: '/storage/emulated/0',
          isInternal: true,
          totalBytes: _totalStorageBytes,
          usedBytes: _usedStorageBytes,
        )
      ];
    } else {
      // All new installs (Cache is empty) must also provide default scrolls to avoid storageVolumes.first crashes
      _storageVolumes = [
        StorageVolume(
          name: 'Internal Storage',
          path: '/storage/emulated/0',
          isInternal: true,
          totalBytes: 0,
          usedBytes: 0,
        )
      ];
    }

    // The auto-encryption service refreshs all local directories with the same name that the camera has reconstructed.
    // Tab: "Class + Expressed" Autocondensed into one, without manual refreshing
    // (2026-10-02 user impairment: page views after consolidation still show old co-existence)
    CryptAutoEncryptService.instance.onMergeCompleted = () async {
      try {
        await refreshAllBrowserTabs();
      } catch (_) {}
    };

    // Assemblage registration font resources after the frame (fire-and-forget, no wait):
    // - Follow the system: registered system theme font + fixed-out plant CJK fallback;
    // - Apply font: only CJK fallback is registered, avoid returning Chinese to vivo theme fonts.
    // notifyListeners triggers re-establishment of the theme; failure remains false and retreats.
    Future<void>.microtask(() async {
      if (_fontFamilyOption == 'system') {
        await _loadSystemThemeFont();
      } else {
        await _loadFallbackFont();
      }
    });
  }

  /// Whether the progress bar is minimized after clicking on "backstage". When it is true, the corresponding page (browse dual-window)
  /// Status Bar / encryption Page Toolbar displays a floating window button that allows you to reopen the progress window.
  final ValueNotifier<bool> progressMinimized = ValueNotifier<bool>(false);

  /// Reopens the callback of the "Stamp Backup Progress" window (to be registered when clicking backstage).
  /// Browse page copying/ cutting progress to recode in floating window buttons without this callback.
  VoidCallback? _resumeCategoryBackup;

  /// Custom progress notifier: all non-null assigns are ignored in backstage mode to avoid a re-ejection of the dialogue box.
  /// Set as null at all times (to close the dialogue box and clear the minimum state).
  final _BackgroundAwareProgressNotifier progressNotifier =
      _BackgroundAwareProgressNotifier();

  /// Enter minimization: When the progress window is closed, mark and wait for the user to click a floating window button to reopen.
  /// [resume] callbacks to reopen the window (category pages for backup; page browsing/cutover null, recoded by floating window buttons).
  void minimizeProgress([VoidCallback? resume]) {
    _resumeCategoryBackup = resume;
    progressMinimized.value = true;
  }

  /// Reopen minimized "substance progress" windows.
  void resumeProgress() {
    final r = _resumeCategoryBackup;
    _resumeCategoryBackup = null;
    progressMinimized.value = false;
    r?.call();
  }

  /// Clears minimization status (call on transfer completion/ cancellation) to remove window buttons.
  void clearMinimizedProgress() {
    _resumeCategoryBackup = null;
    if (progressMinimized.value) progressMinimized.value = false;
  }
  bool _isOperationCancelled = false;
  bool _isPasting = false;
  bool get isPasting => _isPasting;
  bool _isDragging = false;
  bool get isDragging => _isDragging;

  void setDragging(bool value) {
    // notifyListeners (with setFileDragInteracting/ setCategoryReorderInteracting)
    // Same strategy, 2026-11-27: isDragging only slipped by home Listener in ** pointer event
    // Callback ** Read with context.read and do not participate in any build.
    //
    // Once notified, the whole MaterialApp will be rebuilt (outside Consumer).
    // And the long drag "start/ finish" triggers one time each and drags a file = full reconstruction twice.
    // Rebuildings on low-end aircraft (2 ColorScheme.fromSeed (fieldity) + 4
    // ThemeData (constructed) enough to drag the process into a frame.
    _isDragging = value;
  }

  /// Whether the current operation has been "deactivated" (long mission to `Cancelled`).
  /// The caller can use it to replace the "backup failed" hint with a neutral "operation cancelled".
  bool get isOperationCancelled => _isOperationCancelled;

  void cancelOperation() {
    _isOperationCancelled = true;
    _activeTransferClient?.cancel();
  }

  /// Set active transfer client for uploading remote_explorer_screen,
  /// enables cancelOperation() to properly interrupt transmission in _uploadFromLocalClipboard.
  void setActiveTransferClient(RemoteClient? client) {
    _activeTransferClient = client;
  }

  /// Switch to backstage: transmission continues from backstage.
  /// Set backgroundMode = true (no longer empty progress): keep the last progress value,
  /// Facilitates the subsequent reopening of progress windows through floating window buttons. Closes windows by caller (of progress dialogue box)
  /// "backstage" button)
  void runInBackground() {
    progressNotifier.backgroundMode = true;
  }

  RemoteClient? _activeTransferClient;

  List<CustomShortcutModel> _pinnedFolderShortcuts = [];
  List<CustomShortcutModel> get pinnedFolderShortcuts => _pinnedFolderShortcuts;

  List<Map<String, dynamic>> _favorites = [];
  List<Map<String, dynamic>> get favorites => _favorites;

  void addFavorite(String path, String name, bool isDirectory, {bool isRemote = false, String? connectionId, String? group}) {
    if (_favorites.any((e) => e['path'] == path && (e['isRemote'] ?? false) == isRemote)) return;
    _favorites.add({
      'id': DateTime.now().millisecondsSinceEpoch.toString(),
      'path': path,
      'name': name,
      'isDirectory': isDirectory,
      'isRemote': isRemote,
      'group': group != null && group.trim().isNotEmpty ? group.trim() : null,
      if (isRemote && connectionId != null) 'connectionId': connectionId,
    });
    PreferencesService.saveFavorites(_favorites);
    notifyListeners();
  }

  void removeFavorite(String path) {
    _favorites.removeWhere((e) => e['path'] == path);
    PreferencesService.saveFavorites(_favorites);
    notifyListeners();
  }

  bool isFavorite(String path) {
    return _favorites.any((e) => e['path'] == path);
  }

  /// Edit an existing collection: update name/ path/ group by id (priority) or original path position.
  void updateFavorite(Map<String, dynamic> original, {String? name, String? path, String? group}) {
    final id = original['id'] as String?;
    final index = id != null
        ? _favorites.indexWhere((e) => e['id'] == id)
        : _favorites.indexWhere(
            (e) => e['path'] == original['path'] && (e['isRemote'] ?? false) == (original['isRemote'] ?? false),
          );
    if (index < 0) return;
    final updated = Map<String, dynamic>.from(_favorites[index]);
    if (name != null) updated['name'] = name;
    if (path != null) updated['path'] = path;
    if (group != null) {
      final g = group.trim();
      updated['group'] = g.isNotEmpty ? g : null;
    }
    _favorites[index] = updated;
    PreferencesService.saveFavorites(_favorites);
    notifyListeners();
  }

  /// Returns the weighting of all non-empty groups, sorting lists (for grouping)
  List<String> getFavoriteGroups() {
    final groups = <String>{};
    for (final fav in _favorites) {
      final group = (fav['group'] as String?)?.trim();
      if (group?.isNotEmpty == true) groups.add(group!);
    }
    return groups.toList()..sort();
  }

  /// Rename Group: update all collection group fields under the group to a new name.
  /// Empty group name or old name not processed.
  void renameFavoriteGroup(String oldGroup, String newGroup) {
    final old = oldGroup.trim();
    final newG = newGroup.trim();
    if (old.isEmpty || newG.isEmpty || old == newG) return;
    var changed = false;
    for (final fav in _favorites) {
      final g = (fav['group'] as String?)?.trim();
      if (g != null && g == old) {
        fav['group'] = newG;
        changed = true;
      }
    }
    if (changed) {
      PreferencesService.saveFavorites(_favorites);
      notifyListeners();
    }
  }

  /// Delete grouping: remove all collections under the group (group fields are identical), default group is not involved.
  void deleteFavoriteGroup(String group) {
    final g = group.trim();
    if (g.isEmpty) return;
    final before = _favorites.length;
    _favorites.removeWhere((e) {
      final favGroup = (e['group'] as String?)?.trim();
      return favGroup != null && favGroup == g;
    });
    if (_favorites.length != before) {
      PreferencesService.saveFavorites(_favorites);
      notifyListeners();
    }
  }

  /// Drag sorting: Move entry [oldIndex] in the [groupKey] group to before entry [newIndex].
  ///
  /// - [_favorites] is ** a single orderly list of all groups mixed in a table**, UI press `group`
  /// Filter and then display, so moving down within a group is not the same as moving down globally. Place this group on the global list first.
  /// occupied slots are collected (in ascending order), and the new order is written only to those slots; for other groups
  /// Entries are not moved at all; a drag within a group never moves an entry to another group because the index is group-local.
  ///
  /// [groupKey] is a customized group name with default to pass an empty string (consistent with the UI side encryption rule).
  /// [oldIndex] / [newIndex] direct to `ReorderableListView.onReorderItem`:
  /// The return has been converted to newIndex by "remove and insert" instead of -1.
  void reorderFavoriteInGroup(String groupKey, int oldIndex, int newIndex) {
    if (oldIndex == newIndex) return;
    final slots = <int>[];
    for (var i = 0; i < _favorites.length; i++) {
      final g = (_favorites[i]['group'] as String?)?.trim() ?? '';
      if (g == groupKey) slots.add(i);
    }
    if (oldIndex < 0 || oldIndex >= slots.length) return;
    final items = slots.map((i) => _favorites[i]).toList();
    final moved = items.removeAt(oldIndex);
    items.insert(newIndex.clamp(0, items.length), moved);
    for (var k = 0; k < slots.length; k++) {
      _favorites[slots[k]] = items[k];
    }
    PreferencesService.saveFavorites(_favorites);
    notifyListeners();
  }

  void addPinnedFolderShortcut(String path, String label) {
    if (_pinnedFolderShortcuts.any((e) => e.path == path)) return;
    final shortcut = CustomShortcutModel(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      label: label,
      path: path,
      isDirectory: true,
    );
    _pinnedFolderShortcuts.add(shortcut);
    PreferencesService.savePinnedFolderShortcuts(_pinnedFolderShortcuts);
    notifyListeners();
  }

  void removePinnedFolderShortcut(String id) {
    _pinnedFolderShortcuts.removeWhere((e) => e.id == id);
    PreferencesService.savePinnedFolderShortcuts(_pinnedFolderShortcuts);
    notifyListeners();
  }

  String _accentColorOption = 'blue';
  String get accentColorOption => _accentColorOption;

  void setAccentColorOption(String val) {
    if (_accentColorOption == val) return;
    _accentColorOption = val;
    PreferencesService.saveAccentColor(val);
    notifyListeners();
  }

  String _activeAppIcon = 'default';
  String get activeAppIcon => _activeAppIcon;

  Future<bool> setActiveAppIcon(String val) async {
    // - Early withdrawal without "direct return of the same value": values recorded in prefs may actually be effective with the system
    // Alias is inconsistent (overlay installation will reset component enabled status to manifest declaration value), when the user
    // One more card has to be really re-applyed, or it's "no reaction."
    final previous = _activeAppIcon;
    _activeAppIcon = val;
    await PreferencesService.saveActiveAppIcon(val);

    // Custom icons are handled via home screen shortcut (Option B), not via
    // activity-alias, because Android cannot reference a runtime image file
    // from an alias android:icon attribute.
    if (val == 'custom') {
      notifyListeners();
      return true;
    }

    // Use the icon - > toggles for activity-alias (the desktop icon changes with the Alias enabled status).
    // Corresponds to aliases in AndroidManifest/MainActivity.changeAppIcon;
    // Unmatched (e.g. design_* from the old version) returns default aliases.
    final alias = switch (val) {
      'classic2' => 'com.n1g31.z3nf113.MainActivityClassic2',
      'classic3' => 'com.n1g31.z3nf113.MainActivityClassic3',
      'classic4' => 'com.n1g31.z3nf113.MainActivityClassic4',
      'cyberpunk' => 'com.n1g31.z3nf113.MainActivityCyberpunk',
      'glassmorphism' => 'com.n1g31.z3nf113.MainActivityGlassmorphism',
      '3d_gradient' => 'com.n1g31.z3nf113.MainActivity3DGradient',
      'glossy_blue' => 'com.n1g31.z3nf113.MainActivityGlossyBlue',
      'paper_gray' => 'com.n1g31.z3nf113.MainActivityPaperGray',
      'metal_frost' => 'com.n1g31.z3nf113.MainActivityMetalFrost',
      'blue_folder' => 'com.n1g31.z3nf113.MainActivityBlueFolder',
      'blue_folder_white' => 'com.n1g31.z3nf113.MainActivityBlueFolderWhite',
      'blue_folder_gradient' => 'com.n1g31.z3nf113.MainActivityBlueFolderGradient',
      'deep_blue_gold' => 'com.n1g31.z3nf113.MainActivityDeepBlueGold',
      'sunset_zf' => 'com.n1g31.z3nf113.MainActivitySunsetZf',
      // Dark blue gold has been upgraded to the default icon (application ion + MainActivityDefault).
      // No longer as an option for alias; the original default icon becomes an alternative (MainActivityOriginal).
      'original' => 'com.n1g31.z3nf113.MainActivityOriginal',
      'm3_expressive' => 'com.n1g31.z3nf113.MainActivityM3Expressive',
      'minimal_flat' => 'com.n1g31.z3nf113.MainActivityMinimalFlat',
      'neumorphism' => 'com.n1g31.z3nf113.MainActivityNeumorphism',
      _ => 'com.n1g31.z3nf113.MainActivityDefault',
    };
    final ok = await AppManagerService.changeAppIcon(alias);
    if (!ok) {
      // The original side refuses (e.g. alias does not declare AndroidManifest.xml) to roll back.
      // Avoids the inconsistent state of "set page display changed, desktop icon not changed".
      _activeAppIcon = previous;
      await PreferencesService.saveActiveAppIcon(previous);
    }
    notifyListeners();
    return ok;
  }

  String _fontFamilyOption = 'default';
  String get fontFamilyOption => _fontFamilyOption;

  void setFontFamilyOption(String val) {
    if (_fontFamilyOption == val) return;
    _fontFamilyOption = val;
    PreferencesService.saveFontFamily(val);
    notifyListeners();
    // Load system theme fonts as required when "Follow the system font" is selected;
    // CJK fallback is still to be loaded while the fonts are selected to be used to ensure that Chinese is not taken over by system theme fonts.
    if (val == 'system') {
      _loadSystemThemeFont();
    } else {
      _loadFallbackFont();
    }
  }

  ///System theme font successfully registered as FontLoader family.
  /// Theme construction determines whether fontFamily uses 'SystemThemeFont' or null.
  bool _systemFontReady = SystemFontService.isLoaded;
  bool get systemFontReady => _systemFontReady;

  /// Fixed out plant CJK fallback is registered. Non-system fonts overwrite Chinese with it.
  /// Prevent vivo and ROM from replacing sans-servif with theme fonts while Chinese continues to follow the theme.
  bool _cjkFallbackReady = SystemFontService.isFallbackLoaded;
  bool get cjkFallbackReady => _cjkFallbackReady;

  Future<void> _loadSystemThemeFont() async {
    final ok = await SystemFontService.ensureLoaded();
    var changed = false;
    if (ok != _systemFontReady) {
      _systemFontReady = ok;
      changed = true;
    }
    if (SystemFontService.isFallbackLoaded != _cjkFallbackReady) {
      _cjkFallbackReady = SystemFontService.isFallbackLoaded;
      changed = true;
    }
    if (changed) notifyListeners();
  }

  Future<void> _loadFallbackFont() async {
    final ok = await SystemFontService.ensureFallbackLoaded();
    if (ok != _cjkFallbackReady) {
      _cjkFallbackReady = ok;
      notifyListeners();
    }
  }

  String? _customFontPath;
  String? get customFontPath => _customFontPath;

  Future<bool> setCustomFontPath(String? path) async {
    if (path != null) {
      final file = File(path);
      if (!file.existsSync()) return false;
      _customFontPath = path;
      await PreferencesService.saveCustomFontPath(path);
      // Dynamically load the font for the running app
      try {
        final loader = FontLoader('CustomFont');
        final bytes = await file.readAsBytes();
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
        await loader.load();
      } catch (e) {
        debugPrint('Error loading custom font: $e');
        return false;
      }
    } else {
      _customFontPath = null;
      await PreferencesService.saveCustomFontPath(null);
    }
    notifyListeners();
    return true;
  }

  bool _disableLeftBackGesture = false;
  bool get disableLeftBackGesture => _disableLeftBackGesture;

  void toggleDisableLeftBackGesture() {
    _disableLeftBackGesture = !_disableLeftBackGesture;
    PreferencesService.saveDisableLeftBackGesture(_disableLeftBackGesture);
    notifyListeners();
  }

  String _folderIconOption = 'broken';
  String get folderIconOption => _folderIconOption;

  void setFolderIconOption(String val) {
    if (_folderIconOption == val) return;
    _folderIconOption = val;
    PreferencesService.saveFolderIconStyle(val);
    notifyListeners();
  }

  String _menuIconStyle = 'hamburger';
  String get menuIconStyle => _menuIconStyle;

  void setMenuIconStyle(String val) {
    if (_menuIconStyle == val) return;
    _menuIconStyle = val;
    PreferencesService.saveMenuIconStyle(val);
    notifyListeners();
  }

  FileSortType _sortType = FileSortType.nameAsc;
  FileSortType get sortType => _sortType;

  Map<String, FileSortType> _folderSortTypes = {};
  Map<String, FileSortType> get folderSortTypes => _folderSortTypes;

  bool isFolderOverrideEnabled(String path) {
    return _folderSortTypes.containsKey(path);
  }

  void setFolderOverrideEnabled(String path, bool enabled) {
    if (enabled) {
      _folderSortTypes[path] = getSortTypeForPath(path);
    } else {
      _folderSortTypes.remove(path);
    }
    PreferencesService.saveFolderSortTypes(_folderSortTypes);
    
    if (_tabs.isNotEmpty && currentPath == path) {
      final folders = currentFiles.where((e) => e.isDirectory).toList();
      final files = currentFiles.where((e) => !e.isDirectory).toList();
      _sortList(folders, path);
      _sortList(files, path);
      activeTab.currentFiles = [...folders, ...files];
    }
    notifyListeners();
  }

  FileSortType getSortTypeForPath(String path) {
    return _folderSortTypes[path] ?? _sortType;
  }

  void setSortType(FileSortType type) {
    final path = currentPath;
    final hasOverride = isFolderOverrideEnabled(path);
    
    if (hasOverride) {
      if (_folderSortTypes[path] == type) return;
      _folderSortTypes[path] = type;
      PreferencesService.saveFolderSortTypes(_folderSortTypes);
    } else {
      if (_sortType == type) return;
      _sortType = type;
      PreferencesService.saveSortType(_sortType);
    }
    
    if (_tabs.isNotEmpty) {
      // re-sort all loaded tabs under two windows to ensure synchronization between the right and left panels
      for (final tab in _tabs) {
        if (tab.currentFiles.isEmpty) continue;
        final folders = tab.currentFiles.where((e) => e.isDirectory).toList();
        final files = tab.currentFiles.where((e) => !e.isDirectory).toList();
        _sortList(folders, tab.currentPath);
        _sortList(files, tab.currentPath);
        // The directory may not be as big as it is when you move to the size order -- automatically repositioned after recalculating.
        _maybeWarmFolderSizesForSort(folders, tab.currentPath);
        tab.currentFiles = [...folders, ...files];
      }
    }
    notifyListeners();
  }

  FileFilterType _filterType = FileFilterType.all;
  FileFilterType get filterType => _filterType;

  void setFilterType(FileFilterType type) {
    if (_filterType == type) return;
    _filterType = type;
    loadDirectory(currentPath, showLoading: false);
    notifyListeners();
  }

  bool _hideFoldersInFilter = false;
  bool get hideFoldersInFilter => _hideFoldersInFilter;

  void toggleHideFoldersInFilter() {
    _hideFoldersInFilter = !_hideFoldersInFilter;
    if (_tabs.isNotEmpty) {
      loadDirectory(currentPath, showLoading: false);
    }
    notifyListeners();
  }

  static bool matchesFilterForType(String path, FileFilterType filter) {
    switch (filter) {
      case FileFilterType.all:
        return true;
      case FileFilterType.documents:
        final lower = path.toLowerCase();
        const docExts = ['.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx', '.txt', '.csv', '.odt', '.ods', '.odp', '.rtf', '.epub'];
        return docExts.any((ext) => lower.endsWith(ext)) || FileUtils.isTextOrCode(path);
      case FileFilterType.images:
        return FileUtils.isImage(path);
      case FileFilterType.audio:
        return FileUtils.isAudio(path);
      case FileFilterType.videos:
        return FileUtils.isVideo(path);
      case FileFilterType.archives:
        return FileUtils.isArchive(path);
    }
  }

  bool _matchesFilter(String path) {
    return matchesFilterForType(path, _filterType);
  }

  final Map<String, int> _folderMatchingFileCounts = {};

  Future<int> getMatchingFileCount(String folderPath, FileFilterType filter) async {
    final cacheKey = '$folderPath:${filter.name}';
    if (_folderMatchingFileCounts.containsKey(cacheKey)) {
      return _folderMatchingFileCounts[cacheKey]!;
    }

    int count = 0;
    try {
      final dir = Directory(folderPath);
      if (await dir.exists()) {
        final List<FileSystemEntity> entities = await dir.list().toList();
        for (var entity in entities) {
          if (entity is File) {
            if (matchesFilterForType(entity.path, filter)) {
              count++;
            }
          }
        }
      }
    } catch (e) {
      debugPrint('Error counting matching files in $folderPath: $e');
    }

    _folderMatchingFileCounts[cacheKey] = count;
    return count;
  }

  String getFilterTypeName(FileFilterType filter, int count) {
    switch (filter) {
      case FileFilterType.all:
        return '';
      case FileFilterType.documents:
        return count == 1 ? 'document' : 'documents';
      case FileFilterType.images:
        return count == 1 ? 'image' : 'images';
      case FileFilterType.audio:
        return count == 1 ? 'audio' : 'audios';
      case FileFilterType.videos:
        return count == 1 ? 'video' : 'videos';
      case FileFilterType.archives:
        return count == 1 ? 'archive' : 'archives';
    }
  }

  bool _isGridView = false;
  bool get isGridView => _isGridView;

  void setGridView(bool value) {
    if (_isGridView == value) return;
    _isGridView = value;
    PreferencesService.saveIsGridView(_isGridView);
    notifyListeners();
  }

  void toggleViewMode() {
    _isGridView = !_isGridView;
    PreferencesService.saveIsGridView(_isGridView);
    notifyListeners();
  }

  double _iconScale = 1.0;
  double get iconScale => _iconScale;

  void setIconScale(double scale) {
    final clamped = scale.clamp(0.7, 1.5);
    if (_iconScale == clamped) return;
    _iconScale = clamped;
    PreferencesService.saveIconScale(_iconScale);
    notifyListeners();
  }

  double _itemPaddingMultiplier = 0.0;
  double get itemPaddingMultiplier => _itemPaddingMultiplier;

  void setItemPaddingMultiplier(double mult) {
    final clamped = mult.clamp(-0.5, 2.0);
    if (_itemPaddingMultiplier == clamped) return;
    _itemPaddingMultiplier = clamped;
    PreferencesService.saveItemPaddingMultiplier(_itemPaddingMultiplier);
    notifyListeners();
  }

  void _sortList(List<FileItemModel> items, String path) {
    final activeSort = getSortTypeForPath(path);
    switch (activeSort) {
      case FileSortType.nameAsc:
      case FileSortType.nameDesc:
        // Lower key counts only once (decorate-sort): toLowerCase is used to achieve each comparison
        // Two strings, thousands of file directories - tens of thousands of string allocations, all in the main isolate.
        final desc = activeSort == FileSortType.nameDesc;
        final keyed = items
            .map((e) => (item: e, lower: e.name.toLowerCase()))
            .toList();
        keyed.sort((a, b) => desc
            ? FileUtils.compareNaturalLower(
                b.item.name, a.item.name, b.lower, a.lower)
            : FileUtils.compareNaturalLower(
                a.item.name, b.item.name, a.lower, b.lower));
        for (var k = 0; k < items.length; k++) {
          items[k] = keyed[k].item;
        }
        break;
      case FileSortType.dateNewest:
        items.sort((a, b) => b.modified.compareTo(a.modified));
        break;
      case FileSortType.dateOldest:
        items.sort((a, b) => a.modified.compareTo(b.modified));
        break;
      case FileSortType.sizeLargest:
        // Folders participate in sorting by total content size (take _olderSizes cache value; press 0 if not finished)
        // _maybeWarmFolderSizesForSort
        // Fix: old implementation with item.size, folder constant at 0, "sized from big to small" folder
        // Do not participate at all in sorting (the folders containing large files are not in front).
        items.sort((a, b) => _sortSizeOf(b).compareTo(_sortSizeOf(a)));
        break;
      case FileSortType.sizeSmallest:
        items.sort((a, b) => _sortSizeOf(a).compareTo(_sortSizeOf(b)));
        break;
      case FileSortType.type:
        final keyed = items
            .map((e) => (item: e, ext: p.extension(e.name).toLowerCase()))
            .toList();
        keyed.sort((a, b) => a.ext.compareTo(b.ext));
        for (var k = 0; k < items.length; k++) {
          items[k] = keyed[k].item;
        }
        break;
    }

    // Stable-sort pinned files/folders to the top of the list!
    if (items.isNotEmpty) {
      final pinned = <FileItemModel>[];
      final unpinned = <FileItemModel>[];
      for (final item in items) {
        if (PinService.isPinned(item.path)) {
          pinned.add(item);
        } else {
          unpinned.add(item);
        }
      }
      items.clear();
      items.addAll(pinned);
      items.addAll(unpinned);
    }
  }

  /// Sort size: the folder takes the total content size cache (getFolderSize shared cache), the file takes its own size.
  int _sortSizeOf(FileItemModel item) =>
      item.isDirectory ? (_folderSizes[item.path] ?? 0) : item.size;

  Timer? _sizeSortRefreshTimer;
  final Set<String> _sizeSortWarmInFlight = <String>{};

  /// The total size of the anesthetic preheated subdirectories in "sequenced by size".
  ///
  //_sortList sorting is synchronised --
  /// The folder entered the list for the first time without the size data. Here, after the list is loaded/ switched to the size order,
  /// getFolderSize (shared cache with Show Folder Size) for uncooked subdirectories,
  /// The folder will be located in real size for a few seconds every time the current directory is rehearsed.
  ///
  /// Local real path only effective: remote/encrypted/SAF virtual path to getFolderSize sweeps the local
  /// Disk gets the wrong 0 and contaminates the cache and must be removed.
  void _maybeWarmFolderSizesForSort(List<FileItemModel> items, String path) {
    final activeSort = getSortTypeForPath(path);
    if (activeSort != FileSortType.sizeLargest &&
        activeSort != FileSortType.sizeSmallest) {
      return;
    }
    final pending = items
        .where((e) =>
            e.isDirectory &&
            !_folderSizes.containsKey(e.path) &&
            !_sizeSortWarmInFlight.contains(e.path) &&
            e.path.startsWith('/') &&
            !e.path.contains(':'))
        .toList();
    if (pending.isEmpty) return;
    for (final f in pending) {
      _sizeSortWarmInFlight.add(f.path);
      getFolderSize(f.path).then((_) {
        _sizeSortWarmInFlight.remove(f.path);
        _scheduleSizeSortRefresh(path);
      }).catchError((_) {
        _sizeSortWarmInFlight.remove(f.path);
      });
    }
  }

  /// re-sort reorder after completion of subdirectories size calculation: 250ms only refreshed once.
  /// Avoids triggering a page-to-page rearrangement once a large number of directories have been counted.
  void _scheduleSizeSortRefresh(String path) {
    _sizeSortRefreshTimer?.cancel();
    _sizeSortRefreshTimer = Timer(const Duration(milliseconds: 250), () {
      reSortCurrentDirectoryForSize(path);
    });
  }

  /// Reload the current visible directory with the latest size cache (only when the user stops in this path).
  void reSortCurrentDirectoryForSize(String path) {
    if (_tabs.isEmpty) return;
    final tab = activeTab;
    if (tab.currentPath != path || tab.currentFiles.isEmpty) return;
    final folders = tab.currentFiles.where((e) => e.isDirectory).toList();
    final files = tab.currentFiles.where((e) => !e.isDirectory).toList();
    _sortList(folders, path);
    _sortList(files, path);
    tab.currentFiles = [...folders, ...files];
    notifyListeners();
  }

  bool _showHiddenFiles = false;
  bool get showHiddenFiles => _showHiddenFiles;

  /// Filter switch at the beginning of a point independent of "Show hidden files" (default opening).
  /// Even if showHiddenFiles is opened after opening, the browsing page will not be displayed... the beginning file/ directory
  /// (common source for wastebins); restore the original hidden file behaviour after closing.
  bool _excludeDotPrefixedFiles = true;
  bool get excludeDotPrefixedFiles => _excludeDotPrefixedFiles;
  int _excludeDotVersion = 0;

  /// Bottom navigation slot configuration version number: select/ close/ restore default slot entry +1.
  /// slot configuration exists PreferencesService (disk) instead of provider field, HomeScreen with
  /// The bottom bar is subscribed to with fine particle size and the normal notifyListeners() does not trigger their reconstruction.
  /// The bottom bar is signed separately to avoid the full performance of the whole page watch.
  int _bottomTabSlotsVersion = 0;
  int get bottomTabSlotsVersion => _bottomTabSlotsVersion;

  /// slot configuration is dropped and the bottom bar is recreated (get updated slot visibility/entry configuration).
  void refreshBottomTabSlots() {
    _bottomTabSlotsVersion++;
    notifyListeners();
  }

  void setExcludeDotPrefixedFiles(bool value) {
    if (_excludeDotPrefixedFiles == value) return;
    _excludeDotPrefixedFiles = value;
    _excludeDotVersion++;
    PreferencesService.saveExcludeDotPrefixedFiles(value);
    // encryption pages share the same switch as browsing pages to avoid conflicting settings.
    MediaProvider.instance?.applyDotFilterPreference(value);
    notifyListeners();
  }

  static bool isDotPrefixedPath(String path) {
    final normalized = stripRestrictedVariantMarkers(path).replaceAll('\\', '/');
    return normalized.split('/').any((segment) => segment.startsWith('.'));
  }

  bool _autoOpenCreatedFolder = true;
  bool get autoOpenCreatedFolder => _autoOpenCreatedFolder;

  void toggleAutoOpenCreatedFolder() {
    _autoOpenCreatedFolder = !_autoOpenCreatedFolder;
    PreferencesService.saveAutoOpenCreatedFolder(_autoOpenCreatedFolder);
    notifyListeners();
  }

  void toggleHiddenFiles() {
    _showHiddenFiles = !_showHiddenFiles;
    PreferencesService.saveShowHiddenFiles(_showHiddenFiles);
    notifyListeners();
    if (_tabs.isNotEmpty && currentPath.isNotEmpty) {
      loadDirectory(currentPath, showLoading: false);
    }
    // encryption page "Recently" needs to be consistent with the visibility of hidden files from the browsing page: Recreate as soon as the switch is changed
    // Recent list (only clean up the most recent and not trigger a new library).
    MediaProvider.instance?.refreshRecentFilesForHiddenSetting();
  }

  bool _showFloatingAddButton = false;
  bool get showFloatingAddButton => _showFloatingAddButton;

  void toggleFloatingAddButton() {
    _showFloatingAddButton = !_showFloatingAddButton;
    PreferencesService.saveShowFloatingAddButton(_showFloatingAddButton);
    notifyListeners();
  }

  bool _showRemoteCloudBadge = true;
  bool get showRemoteCloudBadge => _showRemoteCloudBadge;

  /// Whether the remote cloud emblem is actually displayed: the user switch is turned on and single window mode. Under two windows, the cloud badge will shield the icon and therefore be forced to hide.
  bool get effectiveShowRemoteCloudBadge => _showRemoteCloudBadge && !_enableSplitScreen;

  void toggleRemoteCloudBadge() {
    _showRemoteCloudBadge = !_showRemoteCloudBadge;
    PreferencesService.saveShowRemoteCloudBadge(_showRemoteCloudBadge);
    notifyListeners();
  }

  bool _defaultToBrowseScreen = false;
  bool get defaultToBrowseScreen => _defaultToBrowseScreen;

  void toggleDefaultToBrowseScreen() {
    _defaultToBrowseScreen = !_defaultToBrowseScreen;
    PreferencesService.saveDefaultToBrowseScreen(_defaultToBrowseScreen);
    notifyListeners();
  }

  void setDefaultToBrowseScreen(bool val) {
    if (_defaultToBrowseScreen == val) return;
    _defaultToBrowseScreen = val;
    PreferencesService.saveDefaultToBrowseScreen(_defaultToBrowseScreen);
    notifyListeners();
  }

  bool get enableDualFingerSwipe => _swipeMode == 'dual';

  // Slide to switch page mode: 'single' or 'dual'
  String _swipeMode = 'single';
  String get swipeMode => _swipeMode;
  bool get enableSingleFingerSwipe => _swipeMode == 'single';

  // Cannot initialise Evolution's mail component.
  // Listener slides into a true, home-drawn area during the drop/ drag-down period and skips this gesture track.
  // To avoid being misconstrued to switch the right and left bread crumbs into a category/fast-tracking page.
  bool _breadcrumbInteracting = false;
  bool get breadcrumbInteracting => _breadcrumbInteracting;
  void setBreadcrumbInteracting(bool value) {
    // Deliberately not notifyListeners: Only home slides Listener to read the current value directly without reconstructing the whole tree.
    _breadcrumbInteracting = value;
  }

  // Tabbar interactively inhibits page slide-over gestures:
  // Listener slides the tab area down/draw as true, home during which to skip this gesture track.
  // Avoid right and left slides from being misconstrued as switching to category pages/fast-tracking pages.
  bool _tabBarInteracting = false;
  bool get tabBarInteracting => _tabBarInteracting;
  void setTabBarInteracting(bool value) {
    // Deliberately not notifyListeners: Only home slides Listener to read the current value directly without reconstructing the whole tree.
    _tabBarInteracting = value;
  }

  // encryption page " Long drag category " inhibits slide-over gestures:
  // Place as true during ReorderableListView drag in custom dialogue (onReorderStart->true/
  // onReorderEnd->false), home's slider Listener thus cancels the tracking of this gesture.
  // Avoids long drag order from being misconstrued as switching to category/Quick Transfer pages.
  bool _categoryReorderInteracting = false;
  bool get categoryReorderInteracting => _categoryReorderInteracting;
  void setCategoryReorderInteracting(bool value) {
    // Deliberately not notifyListeners: Only home slides Listener to read the current value directly without reconstructing the whole tree.
    _categoryReorderInteracting = value;
  }

  // File viewer "Long drag-and-drop file" inhibits page slide-over gestures:
  // Place as true during DraggableItem long press start/draw, drag end/cancell as false,
  // Home slide Listener thus cancels this gesture trace and avoids being misconstrued to right-hand cut by long drag-and-drop.
  bool _fileDragInteracting = false;
  bool get fileDragInteracting => _fileDragInteracting;
  void setFileDragInteracting(bool value) {
    // Deliberately not notifyListeners: Only home slides Listener to read the current value directly without reconstructing the whole tree.
    _fileDragInteracting = value;
  }

  void setSwipeMode(String mode) {
    _swipeMode = mode;
    PreferencesService.saveSwipeMode(mode);
    notifyListeners();
  }

  void toggleSingleFingerSwipe() {
    setSwipeMode(_swipeMode == 'single' ? 'dual' : 'single');
  }

  // Temporary Navigator Status: Jump from Settings Page to Browse Tab
  bool _navigateToBrowseTab = false;
  bool get navigateToBrowseTab => _navigateToBrowseTab;
  final ValueNotifier<bool> _navigateToBrowseTabNotifier = ValueNotifier<bool>(false);
  ValueNotifier<bool> get navigateToBrowseTabNotifier => _navigateToBrowseTabNotifier;

  void setNavigateToBrowseTab(bool value) {
    _navigateToBrowseTab = value;
    // Mandatory notification: Reverse value first, ensure that the ValueNotifier listener is always activated
    if (value) {
      _navigateToBrowseTabNotifier.value = false;
    }
    _navigateToBrowseTabNotifier.value = value;
  }

  // == sync, corrected by elderman ==
  // Note: The global search page is a separate route from the push, and it can't change the `_currentIndex` on the first page.
  // You don't get the "reliance on the current" page.
  // Rewinding of Page State (updating / Sort / Theme Switch / Custom Shortcut).
  // The ValueNotifier Pass tossed the request to home_screen, where it reverts to what it already has.
  // Avoid copying a logic in the search page leading to behavioral drift.

  /// Query word for "search in settings" request (used with [settingsSearchRequestNotifier]).
  String? _pendingSettingsQuery;
  String? get pendingSettingsQuery => _pendingSettingsQuery;

  /// Setup page search request counter:** Self-increment per request**.
  ///
  /// Counting instead of directly comparing query words - after setting the page manually exits the search, the user points the same line
  /// Search results (same search word) must also be able to re-enter the search state.
  final ValueNotifier<int> _settingsSearchRequestNotifier = ValueNotifier<int>(0);
  ValueNotifier<int> get settingsSearchRequestNotifier =>
      _settingsSearchRequestNotifier;
  int get settingsSearchRequestId => _settingsSearchRequestNotifier.value;

  /// Request the first page to the Setup page and send [query] to the Settings Page filter.
  void requestSettingsSearch(String query) {
    _pendingSettingsQuery = query;
    _settingsSearchRequestNotifier.value =
        _settingsSearchRequestNotifier.value + 1;
  }

  /// Shortcut operator to be executed (`refresh`/`sort`/ `customize`/ `toggle_theme`).
  String? _pendingQuickAction;
  String? get pendingQuickAction => _pendingQuickAction;

  /// Shortcut request counter (self-increment per request, synonym [settingsSearchRequestNotifier]).
  final ValueNotifier<int> _quickActionRequestNotifier = ValueNotifier<int>(0);
  ValueNotifier<int> get quickActionRequestNotifier =>
      _quickActionRequestNotifier;

  /// Request the front page to perform a quick operation "depending on the current page status".
  void requestQuickAction(String action) {
    _pendingQuickAction = action;
    _quickActionRequestNotifier.value = _quickActionRequestNotifier.value + 1;
  }

  // Jump to page view and highlight files after decompressing
  String? _pendingBrowsePath;
  String? get pendingBrowsePath => _pendingBrowsePath;
  List<String> _pendingHighlightedPaths = [];
  List<String> get pendingHighlightedPaths => _pendingHighlightedPaths;

  void setPendingBrowseNavigation(String targetPath, List<String> highlightedPaths) {
    _pendingBrowsePath = targetPath;
    _pendingHighlightedPaths = highlightedPaths;
    _navigateToBrowseTab = true;
    _navigateToBrowseTabNotifier.value = true;
  }

  void clearPendingBrowseNavigation() {
    _pendingBrowsePath = null;
    _pendingHighlightedPaths = [];
    _navigateToBrowseTab = false;
    _navigateToBrowseTabNotifier.value = false;
  }

  // Consistency with PreferencesService.getRememberLastFolder(): Default close.
  bool _rememberLastFolder = false;
  bool get rememberLastFolder => _rememberLastFolder;

  void toggleRememberLastFolder() {
    _rememberLastFolder = !_rememberLastFolder;
    PreferencesService.saveRememberLastFolder(_rememberLastFolder);
    notifyListeners();
  }

  // Diagnosing log switch: Default closed, consistent with PreferencesService 's bottom value.
  bool _debugLoggingEnabled = false;
  bool get debugLoggingEnabled => _debugLoggingEnabled;

  void setDebugLoggingEnabled(bool value) {
    if (_debugLoggingEnabled == value) return;
    _debugLoggingEnabled = value;
    WebdavDebugLog.enabled = value;
    PreferencesService.saveDebugLoggingEnabled(value);
    notifyListeners();
  }

  // Default opening (consistent with PreferencesService.getShowFolderFileCount 's bottom value).
  bool _showFolderFileCount = true;
  bool get showFolderFileCount => _showFolderFileCount;

  void toggleFolderFileCount() {
    _showFolderFileCount = !_showFolderFileCount;
    PreferencesService.saveShowFolderFileCount(_showFolderFileCount);
    notifyListeners();
  }

  bool _use24HourFormat = true;
  bool get use24HourFormat => _use24HourFormat;

  void toggleUse24HourFormat() {
    setUse24HourFormat(!_use24HourFormat);
  }

  /// Direct set 12/24 hours (window selection) and synchronize global format preferences.
  void setUse24HourFormat(bool val) {
    _use24HourFormat = val;
    FileUtils.use24HourFormat = val;
    PreferencesService.saveUse24HourFormat(val);
    notifyListeners();
  }

  String _dateFormat = 'yyyy-MM-dd';
  String get dateFormat => _dateFormat;

  /// Set date format (dd/MM/yyy, MM/d/yly, yyy-MM-d, etc.) and synchronise global format preferences.
  void setDateFormat(String fmt) {
    _dateFormat = fmt;
    FileUtils.datePattern = fmt;
    PreferencesService.saveDateFormat(fmt);
    notifyListeners();
  }

  bool _hideTimeAndDate = false;
  bool get hideTimeAndDate => _hideTimeAndDate;

  void toggleHideTimeAndDate() {
    _hideTimeAndDate = !_hideTimeAndDate;
    PreferencesService.saveHideTimeAndDate(_hideTimeAndDate);
    notifyListeners();
  }

  /// Value settings (for "Time and Date Show" Switches: On = Display - hideTimeAndDate=file).
  void setHideTimeAndDate(bool value) {
    if (_hideTimeAndDate == value) return;
    _hideTimeAndDate = value;
    PreferencesService.saveHideTimeAndDate(_hideTimeAndDate);
    notifyListeners();
  }

  bool _showFolderContentsCount = false;
  bool get showFolderContentsCount => _showFolderContentsCount;

  void toggleFolderContentsCount() {
    _showFolderContentsCount = !_showFolderContentsCount;
    PreferencesService.saveShowFolderContentsCount(_showFolderContentsCount);
    notifyListeners();
  }

  bool _showFolderSizes = false;
  bool get showFolderSizes => _showFolderSizes;

  void toggleShowFolderSizes() {
    _showFolderSizes = !_showFolderSizes;
    PreferencesService.saveShowFolderSizes(_showFolderSizes);
    notifyListeners();
  }

  final Map<String, int> _folderItemCounts = {};

  /// Calculate direct number of sub-items in folders.
  /// Local directory uses dart:io emulations; remote directory uses the current tab [RemoteClient.listDirectory]
  /// Statistics, avoid misusing local [Directory] on remote paths leading to always returning to 0.
  /// Same path "in the list" request for combing (see [getFolderItemCount]).
  final Map<String, Future<int>> _folderItemCountInFlight = {};

  Future<int> getFolderItemCount(String folderPath, {bool isRemote = false}) async {
    final cacheKey = isRemote && activeTab.remoteConnection != null
        ? '${activeTab.remoteConnection!.id}::$folderPath'
        : folderPath;

    if (_folderItemCounts.containsKey(cacheKey)) {
      return _folderItemCounts[cacheKey]!;
    }

    // And combust: The same path "not yet cached" was posted multiple times / rebuild at the same time.
    // Only once, the rest repeats the same Future.
    //
    // Why it has to be done: the remote client (SFTP / FTP) uses a single queue of `_serialize()` stringing inside
    // All actions that rely on the list of directories -- repeat requests will not go in parallel, but rather ** lined up for execution**,
    // N repeats that the N waits twice as long, in direct form as "a second or two of access to a directory card."
    final pending = _folderItemCountInFlight[cacheKey];
    if (pending != null) return pending;

    final future = folderPath.startsWith('zip://')
        ? _computeZipFolderItemCount(cacheKey, folderPath)
        : _computeFolderItemCount(
            cacheKey,
            folderPath,
            isRemote: isRemote,
          );
    _folderItemCountInFlight[cacheKey] = future;
    try {
      return await future;
    } finally {
      _folderItemCountInFlight.remove(cacheKey);
    }
  }

  /// Zip:// Number of Items in Virtual Directory (zip stream for getFolderItemCount).
  ///
  /// Direct re-use [_buildZipEntries] -- a list of actually rendered page views** strict homogeneity**
  /// (hidden file filters, deep entry folded weights, directory identical before), counting does not match
  /// The list does not match; if the index hits LRU cache, it is resolved in the isolation area (with a cache bottom).
  /// Failed 0 with Cache, consistent with failure of local directory branch.
  Future<int> _computeZipFolderItemCount(String cacheKey, String virtualPath) async {
    int count = 0;
    try {
      final (zipPath, internalDir) = FileUtils.parseZipVirtualPath(virtualPath);
      final index = await _getZipArchiveCached(zipPath);
      if (index != null) {
        count = _buildZipEntries(index, zipPath, internalDir).length;
      }
    } catch (_) {
      count = 0;
    }
    _folderItemCounts[cacheKey] = count;
    return count;
  }

  Future<int> _computeFolderItemCount(
    String cacheKey,
    String folderPath, {
    required bool isRemote,
  }) async {
    int count = 0;

    if (isRemote && activeTab.remoteClient != null) {
      try {
        final items = await activeTab.remoteClient!.listDirectory(folderPath);
        final showHidden = _showHiddenFiles;
        for (final item in items) {
          final name = item.name;
          if (!showHidden && name.startsWith('.')) {
            continue;
          }
          count++;
        }
      } catch (_) {}
    } else {
      try {
        // Restricted paths (e.g. /Android/data root or other application subdirectories) have been intercepted by FUSE, which is used as a tool to control the use of mobile phones.
        // Standard Directory.list() returns 0 out of an anomaly. App
        // Android/data (Java File API) for "other applications"
        // (File.list() returns null-> empty list, misreported 0 entries. Therefore restricted path priority
        // Walking Root/Shizuku shell (find+stat double path), consistent with browsing layer; shell no
        // If available, then follow the path variant ( '/./' injected with a zero-broad character) straight column and lastly the standard path.
        if (isRestrictedPath(folderPath)) {
          final status = await RootShizukuService.checkStatus();
          final rootOk = status.isRootAvailable;
          final shizukuOk = status.isShizukuAvailable && status.shizukuPermissionGranted;
          if (rootOk || shizukuOk) {
            final shellItems = await RootShizukuService.listFiles(
              folderPath,
              useRoot: rootOk, // Root has full access to the bottom path, priority.
              showHiddenFiles: _showHiddenFiles,
            );
            if (shellItems.isNotEmpty) {
              _folderItemCounts[cacheKey] = shellItems.length;
              return shellItems.length;
            }
          }
          // Underground: Viewes such as Z3nF113's own data only
          final rawItems = await RootShizukuService.listRawPath(
            folderPath,
            showHiddenFiles: _showHiddenFiles,
          );
          if (rawItems != null && rawItems.isNotEmpty) {
            _folderItemCounts[cacheKey] = rawItems.length;
            return rawItems.length;
          }
          // Backwards: straight column with path variant ( '/./' injected with zero wide characters) -- and browsing layer
          // (level 1b/1c for loadDirectory) Same set of bypass passageways. root/Shizuku
          // If not available, some of the devices have a standard API path that still lists real sub-items.
          // Avoid misreporting of 0. One-by-one detection, and all failures fall quietly down the standard path below.
          final variantPaths = <String?>[
            _androidDotVariantPath(folderPath),
            ...androidRestrictedVariants(folderPath),
          ];
          for (final variant in variantPaths) {
            if (variant == null || variant.isEmpty) continue;
            try {
              // Fluid count to avoid a one-off mass of big directories.
              var variantCount = 0;
              await for (final entity in Directory(variant).list()) {
                final name = p.basename(entity.path);
                if (!_showHiddenFiles && name.startsWith('.')) continue;
                variantCount++;
              }
              if (variantCount > 0) {
                _folderItemCounts[cacheKey] = variantCount;
                return variantCount;
              }
            } catch (_) {}
          }
        }
        final dir = Directory(folderPath);
        if (await dir.exists()) {
          final entities = await dir.list().toList();
          final showHidden = _showHiddenFiles;
          for (var entity in entities) {
            final name = p.basename(entity.path);
            if (!showHidden && name.startsWith('.')) {
              continue;
            }
            count++;
          }
        }
      } catch (_) {}
    }

    _folderItemCounts[cacheKey] = count;
    return count;
  }

  final Map<String, int> _folderSizes = {};

  Future<int> getFolderSize(String folderPath, {bool isRemote = false}) async {
    // The remote entry folderPath is **Serviceend Path**, local relativity scans do not sweep anything.
    // Unable to return 0 B -- a remote isolate folder with both display errors and white spawn
    // Real size takes a layered directory to get it, and the cost is much higher than the gain.
    // So this is a direct short return -1 and the caller hides it (the caller agreed -1 = unavailable).
    if (isRemote) return -1;

    if (_folderSizes.containsKey(folderPath)) {
      return _folderSizes[folderPath]!;
    }

    // The restricted path (Android/data, Android/obb et al.) Dart IO was intercepted by the FUSE layer.
    // Directory.listSync returns empty - > misreported 0B. is consistent with getFolderItemCount,
    // Root/Shizuku shell (find+stat bottom/FUSE double path) for real bytes.
    if (isRestrictedPath(folderPath)) {
      final status = await RootShizukuService.checkStatus();
      final rootOk = status.isRootAvailable;
      final shizukuOk = status.isShizukuAvailable && status.shizukuPermissionGranted;
      if (rootOk || shizukuOk) {
        final shellSize = await RootShizukuService.getFolderSizeShell(
          folderPath,
          useRoot: rootOk, // Root has full access to the bottom path, priority.
        );
        if (shellSize != null) {
          _folderSizes[folderPath] = shellSize;
          return shellSize;
        }
      }
    }

    // Offload directory size calculation to a background isolate (compute)
    // to prevent blocking the main UI thread during recursive disk reads.
    int totalSize = await compute(_calculateDirectorySizeSync, folderPath);
    _folderSizes[folderPath] = totalSize;
    return totalSize;
  }

  void clearFolderItemCountsCache() {
    _folderItemCounts.clear();
    _folderSizes.clear();
  }

  bool _showBottomActionBar = false;
  bool get showBottomActionBar => _showBottomActionBar;

  void toggleBottomActionBar() {
    _showBottomActionBar = !_showBottomActionBar;
    PreferencesService.saveShowBottomActionBar(_showBottomActionBar);
    notifyListeners();
  }

  void setBottomActionBar(bool value) {
    if (_showBottomActionBar == value) return;
    _showBottomActionBar = value;
    PreferencesService.saveShowBottomActionBar(_showBottomActionBar);
    notifyListeners();
  }

  // Bottom navigation bar main switch (defined shortcut page configuration): bottom 4-tab folding hidden when closed
  bool _bottomNavBarEnabled = true;
  bool get bottomNavBarEnabled => _bottomNavBarEnabled;

  void setBottomNavBarEnabled(bool value) {
    if (_bottomNavBarEnabled == value) return;
    _bottomNavBarEnabled = value;
    PreferencesService.saveBottomNavBarEnabled(_bottomNavBarEnabled);
    notifyListeners();
  }

  // Navigation Bar Permanent Switch: The bottom 4-tab is also shown on the other (shell) pages when turned on
  // (Class Page / Drawer etc. only in body area, bottom bar still; full page restoration when closed.
  bool _persistentTabBar = false;
  bool get persistentTabBar => _persistentTabBar;

  void setPersistentTabBar(bool value) {
    if (_persistentTabBar == value) return;
    _persistentTabBar = value;
    PreferencesService.savePersistentTabBar(_persistentTabBar);
    notifyListeners();
  }

  // Fixed browsing operating bar (issue#86): scroll without folding after opening. Default false = automatic folding.
  bool _pinBrowseActionBar = false;
  bool get pinBrowseActionBar => _pinBrowseActionBar;

  void setPinBrowseActionBar(bool value) {
    if (_pinBrowseActionBar == value) return;
    _pinBrowseActionBar = value;
    PreferencesService.savePinBrowseActionBar(_pinBrowseActionBar);
    notifyListeners();
  }

  // "issuue #42": null = undefined, rendered as default.
  // Set- > General and Behavior - > Navigator Bar sets this field where the panel shares the custom shortcut page,
  // So two sliders are natural two-way synchronizing (same as the navigation bar switch/ position).
  double? _navBarOpacity;

  /// User-defined bottombar is not transparent; `null` indicates that it has not been customised (by default).
  double? get navBarOpacity => _navBarOpacity;

  /// Opacity actually used for rendering: Back to default 100% if not defined by custom (fully based).
  ///
  /// To keep [navBarOpacityIsOpaque] real and to skip the background of the bottom layer;
  /// Users who want to see glass can lower themselves through a slider.
  double navBarOpacityFor(Brightness brightness) =>
      _navBarOpacity ?? PreferencesService.kNavBarDefaultOpacity;

  /// Whether it's in "completely real" (untransparent = 1.0).
  ///
  /// The bottom bar does not need to be obscured, and uses this to skip BackdropFilter.
  bool navBarOpacityIsOpaque(Brightness brightness) =>
      navBarOpacityFor(brightness) >= 0.999;

  void setNavBarOpacity(double value) {
    final clamped = value.clamp(PreferencesService.kNavBarMinOpacity, 1.0);
    if (_navBarOpacity == clamped) return;
    _navBarOpacity = clamped;
    PreferencesService.saveNavBarOpacity(clamped);
    notifyListeners();
  }

  /// Restore "Follow Subject Default": clear the existing value and return to preset opacity.
  void resetNavBarOpacity() {
    if (_navBarOpacity == null) return;
    _navBarOpacity = null;
    PreferencesService.clearNavBarOpacity();
    notifyListeners();
  }

  bool _showHomeBrowseNav = true;
  bool get showHomeBrowseNav => _showHomeBrowseNav;

  void toggleShowHomeBrowseNav() {
    _showHomeBrowseNav = !_showHomeBrowseNav;
    PreferencesService.saveShowHomeBrowseNav(_showHomeBrowseNav);
    notifyListeners();
  }

  bool _hideNavigationBar = false;
  bool get hideNavigationBar => _hideNavigationBar;

  void toggleHideNavigationBar() {
    _hideNavigationBar = !_hideNavigationBar;
    PreferencesService.saveHideNavigationBar(_hideNavigationBar);
    if (_hideNavigationBar) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: [SystemUiOverlay.top]);
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values);
    }
    notifyListeners();
  }

  bool _showMediaPreviews = true;
  bool get showMediaPreviews => _showMediaPreviews;

  void toggleMediaPreviews() {
    _showMediaPreviews = !_showMediaPreviews;
    PreferencesService.saveShowMediaPreviews(_showMediaPreviews);
    notifyListeners();
  }

  bool _skipOpenWithDialog = false;
  bool get skipOpenWithDialog => _skipOpenWithDialog;

  void toggleSkipOpenWithDialog() {
    _skipOpenWithDialog = !_skipOpenWithDialog;
    PreferencesService.saveSkipOpenWithDialog(_skipOpenWithDialog);
    notifyListeners();
  }

  bool _deleteConfirmEnabled = true;
  bool get deleteConfirmEnabled => _deleteConfirmEnabled;

  void toggleDeleteConfirmEnabled() {
    _deleteConfirmEnabled = !_deleteConfirmEnabled;
    PreferencesService.saveDeleteConfirmEnabled(_deleteConfirmEnabled);
    notifyListeners();
  }

  /// Call after "Delete no more hint" to remove confirmation window ticking, synchronize durability and memory status.
  void setDeleteConfirmEnabled(bool val) {
    _deleteConfirmEnabled = val;
    PreferencesService.saveDeleteConfirmEnabled(val);
    notifyListeners();
  }

  bool _showAddressBar = false;
  bool get showAddressBar => _showAddressBar;

  void toggleShowAddressBar() {
    _showAddressBar = !_showAddressBar;
    PreferencesService.saveShowAddressBar(_showAddressBar);
    notifyListeners();
  }

  bool _amoledMode = false;
  bool get amoledMode => _amoledMode;

  void toggleAmoledMode() {
    _amoledMode = !_amoledMode;
    PreferencesService.saveAmoledMode(_amoledMode);
    notifyListeners();
  }

  void setAmoledMode(bool val) {
    if (_amoledMode == val) return;
    _amoledMode = val;
    PreferencesService.saveAmoledMode(val);
    notifyListeners();
  }

  bool _showRecentFiles = false;
  bool get showRecentFiles => _showRecentFiles;

  void toggleShowRecentFiles() {
    _showRecentFiles = !_showRecentFiles;
    PreferencesService.saveShowRecentFiles(_showRecentFiles);
    notifyListeners();
  }

  bool _enableFolderHighlight = true;
  bool get enableFolderHighlight => _enableFolderHighlight;

  void toggleEnableFolderHighlight() {
    _enableFolderHighlight = !_enableFolderHighlight;
    PreferencesService.saveEnableFolderHighlight(_enableFolderHighlight);
    notifyListeners();
  }

  bool _adaptiveMultiLineNames = false;
  bool get adaptiveMultiLineNames => _adaptiveMultiLineNames;

  void toggleAdaptiveMultiLineNames() {
    _adaptiveMultiLineNames = !_adaptiveMultiLineNames;
    PreferencesService.saveAdaptiveMultiLineNames(_adaptiveMultiLineNames);
    notifyListeners();
  }

  // New settings: Whether to show three-point operation buttons (default open)
  bool _showActionMenuButtons = true;
  bool get showActionMenuButtons => _showActionMenuButtons;
  // New settings: split-screen mode 'all' - 'single ' - dual'
  String _actionMenuDisplayMode = 'all';
  String get actionMenuDisplayMode => _actionMenuDisplayMode;

  /// Calculate properties: whether the current three-point button should be hidden based on showActionMenuButtons and actionMenuDisplayMode.
  /// Compatible with old hideActionMenuButtons call point (!hideActionMenuButtons is displayed).
  bool get hideActionMenuButtons {
    if (!_showActionMenuButtons) return true;
    switch (_actionMenuDisplayMode) {
      case 'single':
        return enableSplitScreen; // Single window mode only shows -> hide when double windows
      case 'dual':
        return !enableSplitScreen; // Dual-window mode only shows -> hidden when single window
      default:
        return false; // Show All 'all'
    }
  }

  void setShowActionMenuButtons(bool val) {
    _showActionMenuButtons = val;
    PreferencesService.saveShowActionMenuButtons(val);
    notifyListeners();
  }

  void setActionMenuDisplayMode(String mode) {
    _actionMenuDisplayMode = mode;
    PreferencesService.saveActionMenuDisplayMode(mode);
    notifyListeners();
  }

  bool _hideActionText = false;
  bool get hideActionText => _hideActionText;

  void toggleHideActionText() {
    _hideActionText = !_hideActionText;
    PreferencesService.saveHideActionText(_hideActionText);
    notifyListeners();
  }

  String _categoryIconShape = 'circle';
  String get categoryIconShape => _categoryIconShape;

  void setCategoryIconShape(String shape) {
    if (_categoryIconShape == shape) return;
    _categoryIconShape = shape;
    PreferencesService.saveCategoryIconShape(shape);
    notifyListeners();
  }

  int _categoriesGridColumns = 3;
  int get categoriesGridColumns => _categoriesGridColumns;

  void setCategoriesGridColumns(int columns) {
    if (_categoriesGridColumns == columns) return;
    _categoriesGridColumns = columns;
    PreferencesService.saveCategoriesGridColumns(columns);
    notifyListeners();
  }

  /// directory card style: 1 = extremely simple (default), 0 = keep borders only.
  int _categoryCardStyle = 1;
  int get categoryCardStyle => _categoryCardStyle;

  void setCategoryCardStyle(int style) {
    if (_categoryCardStyle == style) return;
    _categoryCardStyle = style;
    PreferencesService.saveCategoryCardStyle(style);
    notifyListeners();
  }

  bool _hideNavLabels = false;
  bool get hideNavLabels => _hideNavLabels;

  void toggleHideNavLabels() {
    _hideNavLabels = !_hideNavLabels;
    PreferencesService.saveHideNavLabels(_hideNavLabels);
    notifyListeners();
  }

  String _trailingInfoType = 'none';
  String get trailingInfoType => _trailingInfoType;

  void setTrailingInfoType(String val) {
    if (_trailingInfoType == val) return;
    _trailingInfoType = val;
    PreferencesService.saveTrailingInfoType(val);
    notifyListeners();
  }

  bool _enableDragDrop = false;
  bool get enableDragDrop => _enableDragDrop;

  void toggleEnableDragDrop() {
    _enableDragDrop = !_enableDragDrop;
    PreferencesService.saveEnableDragDrop(_enableDragDrop);
    notifyListeners();
  }

  bool _showDragDropDialog = true;
  bool get showDragDropDialog => _showDragDropDialog;

  void toggleShowDragDropDialog() {
    _showDragDropDialog = !_showDragDropDialog;
    PreferencesService.saveShowDragDropDialog(_showDragDropDialog);
    notifyListeners();
  }

  bool _enableMultipleTabs = true;
  bool get enableMultipleTabs => _enableMultipleTabs;

  void toggleMultipleTabs() {
    _enableMultipleTabs = !_enableMultipleTabs;
    PreferencesService.saveEnableMultipleTabs(_enableMultipleTabs);
    if (!_enableMultipleTabs) {
      // Two panes below the two windows each need a tab and cannot be collected to one, otherwise right pane has no content.
      if (_enableSplitScreen && _tabs.length > 2) {
        _collapseTabsTo(2);
      } else {
        closeOtherTabs();
      }
    }
    notifyListeners();
  }

  /// Multiple tab scope, default single window and dual-window enabled.
  MultiTabPaneMode _multiTabPaneMode = MultiTabPaneMode.all;
  MultiTabPaneMode get multiTabPaneMode => _multiTabPaneMode;

  void setMultiTabPaneMode(MultiTabPaneMode mode) {
    if (_multiTabPaneMode == mode) return;
    _multiTabPaneMode = mode;
    PreferencesService.saveMultiTabPaneMode(mode.name);
    // When you cut back the single window, the accumulated excess tabs under the two windows became unreachable
    // (pane shows only the first two), needs to be absorbed.
    if (_enableSplitScreen && !isMultiTabEnabledInSplitPane && _tabs.length > 2) {
      _collapseTabsTo(2);
    }
    notifyListeners();
  }

  /// Whether multiple tabs are enabled under single window mode.
  bool get isMultiTabEnabledInSinglePane =>
      _enableMultipleTabs &&
      (_multiTabPaneMode == MultiTabPaneMode.singleOnly ||
          _multiTabPaneMode == MultiTabPaneMode.all);

  /// Whether multiple tabs are enabled under dual-window mode.
  bool get isMultiTabEnabledInSplitPane =>
      _enableMultipleTabs &&
      (_multiTabPaneMode == MultiTabPaneMode.splitOnly ||
          _multiTabPaneMode == MultiTabPaneMode.all);

  /// Whether the top tab bar needs to be displayed in the current window mode.
  bool get showTabBar =>
      _enableSplitScreen ? isMultiTabEnabledInSplitPane : isMultiTabEnabledInSinglePane;

  /// dual-window + multiple tabs are effective simultaneously: at this point, there can be more than 2 tab pages and about one pane map each.
  bool get isSplitMultiTabActive => _enableSplitScreen && isMultiTabEnabledInSplitPane;

  /// Index of tabs displayed at or around pane under two windows.
  /// only meaningful at [isSplitMultiTabActive]; otherwise fixed to 0/ 1.
  final List<int> _paneTabIndexes = [0, 1];

  /// Current pane (0 = left, 1 = right) with focus. Tabbars are highlighted and followed here by pane.
  int _activePaneIndex = 0;
  int get activePaneIndex => _activePaneIndex;

  /// returns [paneIndex]'s index of tabs and automatically returns to a safe value when crossing the border.
  int paneTabIndex(int paneIndex) {
    if (_tabs.isEmpty) return 0;
    if (!isSplitMultiTabActive) {
      return paneIndex.clamp(0, _tabs.length - 1);
    }
    final raw = (paneIndex >= 0 && paneIndex < _paneTabIndexes.length)
        ? _paneTabIndexes[paneIndex]
        : 0;
    if (raw < 0 || raw >= _tabs.length) {
      return _activeTabIndex.clamp(0, _tabs.length - 1);
    }
    return raw;
  }

  /// dual-window: returns another pane target tab index for "Source Path pane".
  /// Single window, two windows open or the source path cannot be attributed to any pane returns -1.
  int otherPaneTabIndexForPath(String sourcePath) {
    if (!_enableSplitScreen || _tabs.length < 2) return -1;
    final p0 = _tabs[paneTabIndex(0)].currentPath;
    final p1 = _tabs[paneTabIndex(1)].currentPath;
    final parent = p.posix.dirname(sourcePath);
    if (parent == p0) return paneTabIndex(1);
    if (parent == p1) return paneTabIndex(0);
    return paneTabIndex(1);
  }

  /// Let [paneIndex] match pane get focus.
  void setActivePane(int paneIndex) {
    if (paneIndex < 0 || paneIndex > 1) return;
    _activePaneIndex = paneIndex;
    final target = paneTabIndex(paneIndex);
    if (target != _activeTabIndex) {
      clearSelection();
      _activeTabIndex = target;
    }
    _persistTabs();
    notifyListeners();
    // The tabs corresponding to the window may be restored (never listed), supplemented once.
    ensureTabContentLoaded(target);
  }

  /// dual-window: swap the contents of about two panes, with a focus on the content (rather than the location).
  ///
  /// - Multi-labeled dual-window: exchange pane->tab mapping for `_paneTabIndexes[0]/[1]`;
  /// - Normal dual-window: Direct exchange of `_tabs[0]/[1]` two tab objects (left pane fixed reading)
  /// tab0, right pane fixed reading tab1, object change content)
  void swapPanes() {
    if (!_enableSplitScreen || _tabs.length < 2) return;
    // Focus follows the original content: Switching the original focus position to the other side.
    final flippedPane = _activePaneIndex == 0 ? 1 : 0;
    if (isSplitMultiTabActive) {
      final t = _paneTabIndexes[0];
      _paneTabIndexes[0] = _paneTabIndexes[1];
      _paneTabIndexes[1] = t;
      _activePaneIndex = flippedPane;
      _activeTabIndex = paneTabIndex(flippedPane);
    } else {
      final t = _tabs[0];
      _tabs[0] = _tabs[1];
      _tabs[1] = t;
      _activePaneIndex = flippedPane;
      _activeTabIndex = flippedPane;
    }
    clearSelection();
    _persistTabs();
    notifyListeners();
  }

  /// collapse tab to [keep]: Priority is given to keeping the current active tab and the rest is discarded from the end.
  void _collapseTabsTo(int keep) {
    if (_tabs.length <= keep || keep <= 0) return;
    final activeIndex = _activeTabIndex.clamp(0, _tabs.length - 1);
    final active = _tabs[activeIndex];
    if (activeIndex >= keep) {
      // Activate tabs are not kept, move them to the first and then cut.
      _tabs.removeAt(activeIndex);
      _tabs.insert(0, active);
    }
    _tabs = _tabs.take(keep).toList();
    _activeTabIndex = 0;
    _activePaneIndex = 0;
    _paneTabIndexes[0] = 0;
    _paneTabIndexes[1] = _tabs.length > 1 ? 1 : 0;
    _persistTabs();
  }

  bool _enableSplitScreen = false;
  bool get enableSplitScreen => _enableSplitScreen;

  Set<CategoryFilterType> _categoryFilter = {};
  Set<CategoryFilterType> get selectedCategoryFilters => _categoryFilter;
  bool get isCategoryFilterActive => _categoryFilter.isNotEmpty;
  bool isCategoryFilterSelected(CategoryFilterType type) => _categoryFilter.contains(type);

  /// Filter condition version number: The [currentFiles] filter cache is disabled when the collection is added to and deleted in situ.
  int _categoryFilterVersion = 0;

  bool _rememberCategoryFilter = false;
  bool get rememberCategoryFilter => _rememberCategoryFilter;

  /// Multi-selection switch: click on a class to add or delete in the set; click "All" to empty the collection (show all).
  void toggleCategoryFilter(CategoryFilterType type, {bool? remember}) {
    if (type == CategoryFilterType.none) {
      _categoryFilter.clear();
    } else if (_categoryFilter.contains(type)) {
      _categoryFilter.remove(type);
    } else {
      _categoryFilter.add(type);
    }
    _categoryFilterVersion++;
    if (remember != null) {
      _rememberCategoryFilter = remember;
      PreferencesService.saveRememberCategoryFilter(remember);
    }
    if (_rememberCategoryFilter) {
      PreferencesService.saveCategoryFilters(_categoryFilter);
    }
    notifyListeners();
  }

  void setRememberCategoryFilter(bool val) {
    _rememberCategoryFilter = val;
    PreferencesService.saveRememberCategoryFilter(val);
    if (val) {
      PreferencesService.saveCategoryFilters(_categoryFilter);
    } else {
      // Clear persistent filter conditions when closing memory and avoid using the old condition when the leftover data are turned on next time.
      PreferencesService.saveCategoryFilters({});
    }
    notifyListeners();
  }

  void toggleSplitScreen() {
    _enableSplitScreen = !_enableSplitScreen;
    PreferencesService.saveEnableSplitScreen(_enableSplitScreen);
    
    if (_enableSplitScreen) {
      if (_tabs.length < 2) {
        final homeRight = PreferencesService.getHomeDirectoryRight();
        final rightPath = homeRight ?? (_rootPath.isNotEmpty ? _rootPath : '/');
        final newTab = FolderTab(
          id: DateTime.now().millisecondsSinceEpoch.toString(),
          currentPath: rightPath,
        );
        _tabs.add(newTab);
      }
      // Reset pane map when entering two windows to ensure that each and every one of the existing tabs is assigned to the right and left pane
      _activePaneIndex = 0;
      _paneTabIndexes[0] = 0;
      _paneTabIndexes[1] = _tabs.length > 1 ? 1 : 0;
      final leftIndex = paneTabIndex(0);
      final rightIndex = paneTabIndex(1);
      loadDirectoryForTab(leftIndex, _tabs[leftIndex].currentPath, showLoading: false);
      if (rightIndex != leftIndex) {
        loadDirectoryForTab(rightIndex, _tabs[rightIndex].currentPath, showLoading: false);
      }
    } else {
      _activePaneIndex = 0;
      if (_activeTabIndex >= _tabs.length) {
        _activeTabIndex = 0;
      }
    }
    notifyListeners();
  }

  Future<void> loadDirectoryForTab(
    int tabIndex,
    String path, {
    bool showLoading = true,
    bool clearCache = false,
    bool forceRefresh = false,
    bool recordHistory = false,
  }) async {
    if (tabIndex < 0 || tabIndex >= _tabs.length) return;

    // Serialization: prevent two panes from being updated and causing _activeTabIndex to be overwritten, refreshing the target.
    while (_loadDirectoryForTabLock != null) {
      try {
        await _loadDirectoryForTabLock!.future;
      } catch (_) {}
    }
    final lock = Completer<void>();
    _loadDirectoryForTabLock = lock;

    try {
      final oldIndex = _activeTabIndex;
      _activeTabIndex = tabIndex;
      try {
        await loadDirectory(
          path,
          showLoading: showLoading,
          clearCache: clearCache,
          forceRefresh: forceRefresh,
          recordHistory: recordHistory,
        );
      } finally {
        // The original activeTabIndex must be restored, otherwise the user will switch to pane during the asynchronous refresher.
        // activeTabIndex stays permanently at target tab, leading to address bar/return.
        // Waiting for a global breakdown.
        _activeTabIndex = oldIndex;
        notifyListeners();
      }
    } finally {
      lock.complete();
      if (_loadDirectoryForTabLock == lock) {
        _loadDirectoryForTabLock = null;
      }
    }
  }

  // --- Tab Management ---
  List<FolderTab> _tabs = [];
  int _activeTabIndex = 0;

  /// Tab content to be added as necessary.
  ///
  /// Background: After opening "Remember Last Open Folder", the tab is restored from SharedPreferences,
  /// while [init] lists only the first tab -- the rest of the tabs are empty.
  /// Cut past is a blank and must be manually refreshed to have content (user reality, v3.5.9).
  ///
  /// Here's an additional list at the various portals of "Voice visible":
  /// - [setActiveTab] / [setActivePane] -- Click a tab, click a window;
  /// - The two-window restored right window is loaded directly by [init] (it becomes visible as soon as it opens and cannot wait for the switch).
  ///
  /// Loaded or currently loaded tabs skip directly; load failure is also "tryed",
  /// Let the error state be shown and the user can still refresh manually.
  void ensureTabContentLoaded(int index, {bool showLoading = true}) {
    if (index < 0 || index >= _tabs.length) return;
    final tab = _tabs[index];
    if (tab.hasLoaded || tab.isLoading) return;
    unawaited(loadDirectoryForTab(
      index,
      tab.currentPath,
      showLoading: showLoading,
    ).catchError((_) {}));
  }
  // loadDirectoryForTab will temporarily switch global _activeTabIndex if two panes are updated
  // _activeTabIndex will be overridden, and if there is an overlap between the current or back-office queries and manual updates. _activeTabIndext will be covered.
  // It causes the target to be refreshed. Simple Future locking.
  Completer<void>? _loadDirectoryForTabLock;

  /// Record which remote directory on each tab is uploading and finalising (backstage roundup)
  /// [scheduleRemoteRefreshAfterUpload] not finished.
  /// Visible directory refresher used to suppress the same path in [loadDirectory] to prevent manual refreshing /
  /// auto-repair exposure to the user of the OpenList staging cache stored on this machine (question 2/3 for
  /// Supplementary defense: Even if there is a refreshing entrance to the interrogation logic, it can be hidden)
  final Map<int, Set<String>> _pendingFinalizePaths = {};

  // ─ --encrypted mount point (CryptVFS) cache -- -- --- -- --— -- -- - -- -- — ---- ---— -- -- -- ... -- --... -- --
  List<CryptMountPoint> _cryptMountPoints = [];
  bool _cryptMountsLoaded = false;

  /// "Temporary mount points as needed" cache: directory path -> mount point.
  ///
  /// Persistent mount points are not allowed, but some directories do contain encrypted content -
  /// Typically files are encrypted in situ under `/storage/emulated/0`.
  /// The root directory strictly forbids persistent mount points (`containsPath` matches all paths -> the whole storage
  /// would be treated as an encrypted directory; a past incident was "all folders locked, new content blank")
  /// But once it is removed, it can only be shown as ciphertext.
  /// So the rule is: "When a directory contains ciphertext, mount it temporarily."
  ///
  /// - Must be cached: constructing [CryptMountPoint] runs a scrypt key derivation (about 100 ms),
  /// Every browse/open would cause visible jank; decryption also depends on the same instance.
  final Map<String, CryptMountPoint> _ephemeralCryptMounts = {};

  /// "Archive ID -> Crypt configuration" cache: avoids repeatedly deserializing the same file.
  /// Empty in [refreshCryptMountPoints].
  final Map<String, RcloneCryptConfig> _cryptConfigCache = {};

  /// Encrypted mount point version number: each time [refreshCryptMountPoints] increases itself,
  /// For subscriber perception changes such as the "in situ encryption" list of safes and auto-reopening (no reboot required).
  final ValueNotifier<int> cryptMountRevision = ValueNotifier<int>(0);

  ///Crypt configuration to use for [path] resolution.
  ///
  /// Prefer to "Trouble -> Archives" binding (different files/ folders can use different keys).
  /// Refund the current default file when unbound; neither backs up legacy single group of files.
  Future<RcloneCryptConfig?> _cryptConfigFor(String path) async {
    try {
      final profile = await CryptProfileService.instance.resolveFor(path);
      if (profile != null && profile.password.isNotEmpty) {
        final cached = _cryptConfigCache[profile.id];
        if (cached != null) return cached;
        final config = profile.toConfig();
        _cryptConfigCache[profile.id] = config;
        return config;
      }
    } catch (_) {}
    return VaultCryptService.instance.getMasterConfig(path: path);
  }

  /// Load Encrypted Mounting Point Configuration (Longload, loaded on first access to encrypted directory)
  Future<void> _ensureCryptMountsLoaded() async {
    if (_cryptMountsLoaded) return;
    try {
      var mounts = await CryptMountService.loadMountPoints();
      // - Lasting mount point password from secure storage (Android Keystore). Once reading failed
      // `config.password` will be empty.
      // And key derivatives don't get the password - > `decryptFileName` must have missed - ~ The page can only be viewed with a ciphertext name**
      // (User shows "encrypted viewing of pages is still an encrypted file" and restarting is not recoverable)
      // Here, the main password in "encrypted settings" is filled with the safe page.
      // `_loadMountsWithMasterPassword()` behaviors are consistent -- only memory copies are filled and no rewrite.
      if (mounts.any((m) => m.config.password.isEmpty)) {
        // The directory may be bound to a non-default file, but it can also be analyzed by its own path, per mount point.
        // Harmonisation of the default file completion will result in its file name being unsettled (showed as encrypted).
        final patched = <CryptMountPoint>[];
        for (final m in mounts) {
          if (m.config.password.isEmpty) {
            final cfg = await _cryptConfigFor(m.physicalPath);
            if (cfg != null) {
              patched.add(m.copyWith(password: cfg.password));
              continue;
            }
          }
          patched.add(m);
        }
        mounts = patched;
      }
      _cryptMountPoints = mounts;
    } catch (_) {
      _cryptMountPoints = [];
    }
    _cryptMountsLoaded = true;
    // Auto-associated switch changes - Retrieving the automatically registered directory must refresh the mount point and re-sorting the current one
    // Directory: Browse pages on switch off ** Immediately **Return to normal file view (ciphertext file name), otherwise the user
    // See, "Close the switch and decrypt it." Equivalence.
    CryptAutoEncryptService.onAutoAssocChanged = _onAutoAssocChanged;
    // Import a directory of encrypted files in the list, construct temporary mount points by "encryption settings" master password,
    // To allow the browsing pages to be decrypted without reboot (previously only from an import scan at the time of recommencement).
    // In the form of "Import/In situ Encryption, Page Browser is still confidential and Reboot only refreshes".
    await _appendImportedDirMounts();
    // Registration form for "exact encrypted directory" (possibly containing store root directory)-> mounted as required.
    // This is the basis for certainty that browsing pages can correctly display/open passwords under root directory**,
    // Do not rely on any inspirational detection.
    await _appendRecordedDirMounts();
    // The Associated Remote Encryption Directory Registration Form - > Construct the remote mount point (client decryption) and register.
    await _appendRemoteDirMounts();
    // Initialised stream decryption server and registered mount point (for video/audio edge decrypt while playing)
    try {
      await CryptStreamServer.instance.ensureInitialized();
      CryptStreamServer.instance.registerMounts(_cryptMountPoints);
    } catch (_) {}
  }

  /// "Auto-associated" switch changes ([CryptAutoEncryptService.onAutoAssocChanged]):
  /// The service side has recovered the automatically registered directory, which is responsible for keeping the **browsing pages on-site** --
  /// Reload Mounting Point + Record the current directory. This is also where the switch opens (newly recognized after re-sorting).
  //_Other Organiser
  Future<void> _onAutoAssocChanged() async {
    await refreshCryptMountPoints();
    final path = activeTab.currentPath;
    if (path.isEmpty) return;
    try {
      await loadDirectory(path, showLoading: false, clearCache: true);
    } catch (e) {
      debugPrint('[Z3nF113] Failed to reload directory after auto-association toggle: $e');
    }
  }

  /// Add a (non-persistent) mount point to the main password for each encrypted ** entry in the Import List.
  ///
  /// - Mounting point must be built in the entry ** parent directory**: The encrypted directory itself is also encrypted,
  /// The browsing page can be decrypted back to the original format only if the parent directory is mounted.
  /// (previously using its own path directly for directory entries as a mount point, resulting in parent directories not being overwritten ->
  /// Browsing page still displays a ciphertext name.)
  ///
  /// Add the directory only when it has not been covered by any sustainable/refilled point to avoid duplication.
  Future<void> _appendImportedDirMounts() async {
    try {
      final entries = await VaultImportStore.load();
      if (entries.isEmpty) return;
      final added = <CryptMountPoint>[];
      for (final e in entries) {
        // Only handle encrypted entries; unencrypted (historical legacy) entries should not make parent directories encrypted
        if (!e.encrypted) continue;
        // An old entry that no longer exists on disk skips to avoid creating an invalid mount point
        if (FileSystemEntity.typeSync(e.path) == FileSystemEntityType.notFound) {
          continue;
        }
        final dir = p.dirname(e.path);
        if (dir.isEmpty || _isStorageRootMount(dir)) continue;
        final covered = _cryptMountPoints.any(
              (m) => !m.isSandboxMode && m.containsPath(dir),
            ) ||
            added.any((m) => m.containsPath(dir));
        if (covered) continue;
        // Configure by this directory: it may bind non-default files
        final config = await _cryptConfigFor(dir);
        if (config == null) continue;
        added.add(
          CryptMountPoint(
            physicalPath: dir,
            config: config,
            name: p.basename(dir),
          ),
        );
      }
      if (added.isNotEmpty) {
        _cryptMountPoints = [..._cryptMountPoints, ...added];
      }
    } catch (_) {}
  }

  /// Directory for "executed encryption" (registration form [CryptMountService.loadEncryptedDirs])
  /// Reconstruct mount points as required.
  ///
  /// Differentiation from Lasting Mounting Point: Registration Table** allows for the storage of root directory**. Root directory cannot serve as Lasting Loading Point
  /// (`containsPath` Hit Whole - > The whole store is used as an encrypted directory) but once it's excluded,
  /// ciphertext under root directory are completely unavailable -- page views are available ** Virtual path**
  /// (Doesn't exist on disk) It doesn't even work with the RCLONE map.
  /// In the form of browsing pages displaying ciphertext names, clicking in folder blanks, audio video images cannot be opened.
  /// The registration form is a definitive record of the "user did encrypt here" so that the mount is accurate and secure.
  Future<void> _appendRecordedDirMounts() async {
    try {
      final dirs = await CryptMountService.loadEncryptedDirs();
      if (dirs.isEmpty) return;
      final added = <CryptMountPoint>[];
      for (final dir in dirs) {
        if (dir.isEmpty) continue;
        if (!await Directory(dir).exists()) continue; // Old records (dir deleted)
        if (_cryptMountPoints.any((m) => !m.isSandboxMode && m.physicalPath == dir)) {
          continue;
        }
        // Cannot initialise Evolution's mail component.
        // Here's O (1) to get the original key.
        final config = await _cryptConfigFor(dir);
        if (config == null) continue;
        final mount = await _buildMountForDir(dir, config);
        if (mount != null) added.add(mount);
      }
      if (added.isNotEmpty) {
        _cryptMountPoints = [..._cryptMountPoints, ...added];
      }
    } catch (_) {}
  }

  /// Constructs each record in the associated remote encryption directory registry** remote ** mount point.
  ///
  /// Remote mount point does not have a disk physical path: the message is stored at the back end (SFTP/WebDAV/TH2PH/PMH3PH).
  /// locally decrypted by client by block (see [RemoteCryptFile]). Password by recorded file id
  /// Retrieval (Default with current default file/ master password). Synchronize registration to [CryptStreamServer] after construction,
  /// Position to a remote backend when the current play decrypts.
  Future<void> _appendRemoteDirMounts() async {
    try {
      final records = await CryptMountService.loadRemoteEncryptedDirs();
      if (records.isEmpty) return;
      final added = <CryptMountPoint>[];
      for (final r in records) {
        RcloneCryptConfig? config;
        final profileId = r.profileId;
        if (profileId != null && profileId.isNotEmpty) {
          final profile = await CryptProfileService.instance.byId(profileId);
          config = profile?.toConfig();
        }
        config ??= await VaultCryptService.instance.getMasterConfig();
        if (config == null) continue;
        added.add(CryptMountPoint.remote(
          connId: r.connId,
          basePath: r.serverPath,
          config: config,
          profileId: r.profileId,
          name: r.name,
        ));
      }
      if (added.isEmpty) return;
      _cryptMountPoints = [..._cryptMountPoints, ...added];
      try {
        await CryptStreamServer.instance.ensureInitialized();
        CryptStreamServer.instance.registerRemoteMounts(added);
      } catch (_) {}
    } catch (_) {}
  }

  /// Embrace** Remote Encryption Directory** (client decrypted filename) for remote encryption browsers and safe list.
  ///
  /// [virtualPath] shape like `cryptremote://{connId}|{serverEncryptedPath}`.
  /// will create/disconnect remote connections (v1 read-only, non-resident) by constructing and registering remote mount points as required.
  Future<List<CryptFileEntry>> listRemoteCryptDir(
    String virtualPath, {
    bool onlyEncrypted = false,
    bool showHidden = false,
  }) async {
    await _ensureCryptMountsLoaded();
    var resolved = CryptStreamServer.instance.findRemoteMount(virtualPath);
    resolved ??= await _buildRemoteMountForPath(virtualPath);
    final mount = resolved;
    if (mount == null) throw StateError('Remote encrypted mount not found: $virtualPath');
    if (CryptStreamServer.instance.findRemoteMount(virtualPath) == null) {
      CryptStreamServer.instance.registerRemoteMount(mount);
    }
    NetworkConnectionModel? conn;
    for (final c in NetworkConnectionsService.getConnections()) {
      if (c.id == mount.remoteConnId) {
        conn = c;
        break;
      }
    }
    if (conn == null) throw StateError('Remote connection not found: ${mount.remoteConnId}');
    final client = NetworkConnectionsService.buildRemoteClient(conn);
    await client.connect();
    try {
      return await RemoteCryptDirectoryLister(mount, client).listDirectory(
        virtualPath,
        showHidden: showHidden,
        onlyEncrypted: onlyEncrypted,
      );
    } finally {
      try {
        await client.disconnect();
      } catch (_) {}
    }
  }

  /// "Auto-associated Remote Encryption File": the password is determined using a remote directory list of ** that has already been pulled from **.
  /// Registered as Associated Remote Encryption Directory, which will then appear remotely in the safe "In situ Encryption"
  /// Area, with an explicit name to open and decrypt.
  ///
  /// - only ** name level check back and forth** ([CryptOperations.isCipherFileName] /
  /// [CryptOperations.isCipherDirName]: No additional web requests and no reading of the contents,
  /// Cost is negligible. The cost is that the obfuscate mode (file name almost remains explicit) cannot be identified --
  /// already described in the set page caption and [CryptOperations.isCipherFileName] under this mode
  /// Natural returns false, no miscalculation.
  ///
  /// Hit threshold (>=2 hits, ** does not see ratio**): Mixed directory (ciphertext + plaintext files co-exist) same
  /// Linkage - name-level check-in on the probability of a celebratory death by an explicit name of about 1e-5, 2 hits can be convicted,
  /// has nothing to do with the ratio.
  /// [connId] Current remote connection id; directory path on the [serverDir] server;
  /// [items] just listed entry. Returns whether a directory has been registered for **new**
  /// "Auto-associated Remote Encryption File": When browsing a remote directory, local determination is made using the ** pulled list**
  /// Whether this directory is encrypted; hits are registered in the associated remote encryption directory.
  ///
  /// - Candidate profile must **through **: Encryption upload ([encryptUploadToRemoteDir]) allows designation
  /// profileId, fully possible on the user device "encrypted with B file, currently defaulted to A archive". Take only
  /// [VaultCryptService.getMasterConfig] (default archive) is not fully matched by a back-to-back checkup.
  /// Expressed as "Switch on and nothing happens." So default configuration +
  /// All files are checked (by means of weight) and either shot is registered with it and the id of the file is hit.
  /// Together -- is consistent with the [_buildRemoteMountForPath] configuration link,
  /// Then open the directory in the safe to decode the name.
  Future<bool> _maybeAutoAssociateRemoteDir(
    String connId,
    String serverDir,
    List<RemoteFileItem> items,
  ) async {
    if (!CryptAutoEncryptService.instance.autoAssociateRemote) return false;
    if (connId.isEmpty || serverDir.isEmpty || items.isEmpty) return false;
    try {
      final normalized = CryptMountService.normalizePosix(serverDir);
      final existing = await CryptMountService.loadRemoteEncryptedDirs();
      if (existing.any(
        (r) => r.connId == connId && r.serverPath == normalized,
      )) {
        return false;
      }
      // Candidature configuration (in order of priority): Default archive/legacy priority, rest of file fallback.
      final candidates = <CryptCandidate>[];
      final master = await VaultCryptService.instance.getMasterConfig();
      if (master != null && master.password.isNotEmpty) {
        candidates.add(CryptCandidate(null, master));
      }
      for (final profile in await CryptProfileService.instance.loadProfiles()) {
        final cfg = profile.toConfig();
        if (cfg.password.isEmpty) continue;
        final key = CryptCandidate(profile.id, cfg).configKey;
        if (candidates.any((c) => c.configKey == key)) continue;
        candidates.add(CryptCandidate(profile.id, cfg));
      }
      if (candidates.isEmpty) {
        debugPrint('[Z3nF113][autoAssocRemote] No encryption configuration available; skipping: $normalized');
        return false;
      }
      final idx = RemoteCryptAutoAssoc.matchConfigIndex(
        items,
        serverDir: normalized,
        configs: candidates.map((c) => c.config).toList(),
      );
      if (idx == null) {
        debugPrint(
          '[Z3nF113][autoAssocRemote] No match: $normalized'
          ' (${candidates.length} candidate configurations)',
        );
        return false;
      }
      final hit = candidates[idx];
      await CryptMountService.addRemoteEncryptedDir(
        connId,
        normalized,
        profileId: hit.profileId,
        source: 'auto',
      );
      await refreshCryptMountPoints();
      debugPrint(
        '[Z3nF113][autoAssocRemote] Matched and registered: $normalized'
        '（profile=${hit.profileId ?? 'master'}）',
      );
      return true;
    } catch (e) {
      debugPrint('[Z3nF113][autoAssocRemote] Decision failed: $e');
      return false;
    }
  }

  /// enumerate all the associated remote encryption directories ** Direct sub-items ** (in situ encryption in safe)
  ///
  /// Individual association failure should not drag the whole: try/ catch by article and continue.
  Future<List<CryptFileEntry>> listAllRemoteCryptDirs({
    bool onlyEncrypted = true,
  }) async {
    await _ensureCryptMountsLoaded();
    final records = await CryptMountService.loadRemoteEncryptedDirs();
    final out = <CryptFileEntry>[];
    for (final r in records) {
      final root = 'cryptremote://${r.connId}|${r.serverPath}';
      try {
        out.addAll(await listRemoteCryptDir(root, onlyEncrypted: onlyEncrypted));
      } catch (e) {
        debugPrint('[Z3nF113] Failed to enumerate remote encryption directory $root: $e');
      }
    }
    return out;
  }

  /// Refresh encryption mount points and re-enumerate all open local tab directories,
  /// Lets the decrypt file immediately after the "Import / Decrypt" page (no need to restart application).
  Future<void> refreshAllBrowserTabs() async {
    await refreshCryptMountPoints();
    final count = _tabs.length;
    for (int i = 0; i < count; i++) {
      final tab = _tabs[i];
      if (tab.isRemote || tab.remoteClient != null) continue;
      if (tab.currentPath.isEmpty) continue;
      await loadDirectoryForTab(i, tab.currentPath, showLoading: false, clearCache: true);
    }
  }

  /// Refresh Encrypted Mountpoint Cache (call after encryption settings page changes)
  Future<void> refreshCryptMountPoints() async {
    _cryptMountsLoaded = false;
    // The addition/decryption changes the contents of the directory (ciphertext appear or disappear) and the basis for determining temporary mount points lapses,
    // It must be emptied and allowed to re-detect the next browsing, otherwise there will be "decrypted and still displayed as an encrypted directory".
    _ephemeralCryptMounts.clear();
    // Files/strings may have been modified and configuration caches disabled
    _cryptConfigCache.clear();
    await _ensureCryptMountsLoaded();
    notifyListeners();
    // Notify the subscriber (in situ encrypted list of safes, etc.) that the mount point has changed and triggers automatic retweaking.
    cryptMountRevision.value = cryptMountRevision.value + 1;
  }

  /// Determines whether the given physical path is a mount point at the level of the whole device root directory.
  /// This kind of mount (e.g. /storage/emulated/0) uses the entire memory as an encrypted directory.
  /// leads to locking of all folders for browsing pages, empty after entering ... is an error configuration and should be ignored.
  bool _isStorageRootMount(String physicalPath) =>
      CryptMountService.isStorageRootPath(physicalPath);

  /// Search for an encrypted mount point containing a given path (maximum match).
  ///
  /// For "open/ decrypt file": contains the sandbox mount point (the vault sandbox file needs it).
  ///
  /// - Here** does not exclude mount points at the root directory level: from [_cryptMountPoints]
  /// Root mount point may only come from the "In situ Encryption Directory Register" (user did encrypt in root directory).
  /// and `loadMountPoints()` has read side-filtered the legacy of historical error root mount point.
  /// Early versions exclude root directories here all the time, resulting in a failure to get mount-points in the ciphertext under the root directory -
  /// Show ciphertext names, click in folder blanks, audio-visual images can't be opened.
  CryptMountPoint? _findCryptMountForPath(String path) {
    CryptMountPoint? best;
    for (final mount in _cryptMountPoints) {
      if (mount.containsPath(path)) {
        if (best == null || mount.physicalPath.length > best.physicalPath.length) {
          best = mount;
        }
      }
    }
    return best;
  }

  /// Search for an encrypted mount point for "Browsing Path + Map Insignia" (maximum match).
  ///
  /// Different from [_findCryptMountForPath]: extra sandbox exclusion mode mount point
  /// (The sandbox safe directory is handled by the safe page itself and should not be viewed as CryptVFS on the browse page
  /// directory decrypt; this agreement is consistent with `!mount.isSandboxMode` for vault_crypt_service)
  CryptMountPoint? _findCryptMountForBrowse(String path) {
    CryptMountPoint? best;
    for (final mount in _cryptMountPoints) {
      if (mount.isSandboxMode) continue;
      if (mount.containsPath(path)) {
        if (best == null || mount.physicalPath.length > best.physicalPath.length) {
          best = mount;
        }
      }
    }
    return best;
  }

  /// Follow the [path] ancestors up step by step, looking for the first mount point in the directory where there is indeed a message.
  ///
  /// Necessity: the name of the encrypted directory on disk is encrypted and page views are ** Virtual (decrypted) path**.
  /// For example, `/storage/emulated/0/MyFolder` does not exist on disk when the root directory is mounted
  /// (real name is `<ciphertext>`), direct detection of the path must fail - > No mount point found - ~
  //_Other Organiser
  /// Redetect to get the correct mount point and then restore the real path from `virtualToPhysical`.
  Future<CryptMountPoint?> _ancestorCryptMountFor(String path) async {
    var dir = p.dirname(path);
    for (var i = 0; i < 12; i++) {
      if (dir.isEmpty || dir == '/' || dir == '.') return null;
      if (await Directory(dir).exists()) {
        final mount = await _ephemeralMountForDir(dir);
        if (mount != null) return mount;
      }
      final parent = p.dirname(dir);
      if (parent == dir) return null;
      dir = parent;
    }
    return null;
  }

  /// To "the directory does exist in ciphertext, but the directory does not allow temporary mount points for directory construction.
  ///
  /// Trigger scene: In situ encryption takes place at locations such as `/storage/emulated/0`.
  /// The persistence of this type of path will hit all the paths (see [_ephemeralCryptMounts] Comment).
  /// So clearly excluded by the browsing/decryption layer; but excluding it would only appear as a ciphertext file.
  /// Use "Find as required + Memory Mount" to balance the two: Only in the directory ** really exists
  ///Temporarily mounted, common directory (including ordinary files) detected failed, zero mounted.
  Future<CryptMountPoint?> _ephemeralMountForDir(String dirPath) async {
    final cached = _ephemeralCryptMounts[dirPath];
    if (cached != null) return cached;
    try {
      // Disassemble profiles by directory (string priority) and do not use default files to detect the ciphertext of other files
      final config = await _cryptConfigFor(dirPath);
      if (config == null) return null;
      if (!await CryptOperations.dirContainsCiphertext(
        dirPath,
        config: config,
      )) {
        return null;
      }
      // "Autoconnected Local Encryption File": Confirms that there is a ciphertext in the directory.
      // Registration form ". Since then, browsing/decryption has been based on certainty (as well as automatic recovery after the application of data).
      // And the directory will appear in the safe "In situ Encryption" list.
      // Directory content, zero extra IO.
      //
      // Also take a copy of this service's "auto-associated cache book": these registers are recovered when the switch is off.
      // "Close the switch as an encrypted directory." It's not here.
      // In the accounts, it's not affected by the switch off.
      if (CryptAutoEncryptService.instance.autoAssociateLocal) {
        await CryptMountService.addEncryptedDir(dirPath);
        await CryptMountService.addAutoAssocLocalDir(dirPath);
      }
      return await _buildMountForDir(dirPath, config);
    } catch (_) {
      return null;
    }
  }

  /// Returns the list of items that have been made "hidden/type filtering + sorting" by generic (non-encrypted) directories.
  ///
  /// Used in two places: a normal list of unencrypted directories; and 2 the bottom of an encrypted directory when it fails
  /// (worst display ciphertext names and never return empty lists -- empty lists make users think files are missing).
  Future<List<FileItemModel>> _listPlainDirectory(String path) async {
    final dir = Directory(path);
    if (!await dir.exists()) return [];

    final entities = await dir.list().toList();
    // Batch stat (200 per batch, release event cycle between batches): with MediaProvider._preloadStats
    // The same fix -- before that, Future.wait had a one-time simultaneous distribution of thousands of files stat, IO callbacks
    // The flood cycle, UI stuck directly when the big directory entered.
    final items = <FileItemModel>[];
    const batch = 200;
    for (var i = 0; i < entities.length; i += batch) {
      final chunk = entities.skip(i).take(batch);
      items.addAll(
          await Future.wait(chunk.map((e) => FileItemModel.fromEntityAsync(e))));
      if (i + batch < entities.length) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    final folders = <FileItemModel>[];
    final files = <FileItemModel>[];
    for (final item in items) {
      if (!_showHiddenFiles && item.isHidden) continue;
      if (item.isDirectory) {
        folders.add(item);
      } else {
        files.add(item);
      }
    }

    final filteredFiles = _filterType == FileFilterType.all
        ? files
        : files.where((e) => _matchesFilter(e.path)).toList();
    final filteredFolders = (_filterType != FileFilterType.all && _hideFoldersInFilter)
        ? <FileItemModel>[]
        : folders;

    _sortList(filteredFolders, path);
    _sortList(filteredFiles, path);
    _maybeWarmFolderSizesForSort(filteredFolders, path);

    return [...filteredFolders, ...filteredFiles];
  }

  /// returns done with root / Shizuku shell direct column** filesystem root directory `/`**
  /// the entry "hidden/type filter + sorting"; root and Shizuku returns null.
  ///
  /// Call only in [loadDirectory]'s "Dart IO" sub-branch. With Android/data
  /// Go shell Same: App Process Identity Unread System Directory to be read by shell.
  /// Note that [RootShizukuService.listFiles] has an unprecedented suffix for root directory, command side
  /// `shellListDirArg` returns to `/` (or otherwise `find ""` reporting error - > list is permanently empty).
  Future<List<FileItemModel>?> _listSystemRootViaShell() async {
    try {
      final status = await RootShizukuService.checkStatus();
      final shizukuOk = status.isShizukuAvailable && status.shizukuPermissionGranted;
      if (!shizukuOk && !status.isRootAvailable) return null;
      // Priority consistent with restricted directory branch: Shizuku has been authorized to give priority, sub-rot.
      final useRoot = !shizukuOk;
      activeTab.isRootAvailable = status.isRootAvailable;

      final items = await RootShizukuService.listFiles(
        '/',
        useRoot: useRoot,
        showHiddenFiles: _showHiddenFiles,
      );
      if (items.isEmpty) return null;

      final folders = items.where((e) => e.isDirectory).toList();
      final files = items.where((e) => !e.isDirectory).toList();
      final filteredFiles = _filterType == FileFilterType.all
          ? files
          : files.where((e) => _matchesFilter(e.path)).toList();
      final filteredFolders = (_filterType != FileFilterType.all && _hideFoldersInFilter)
          ? <FileItemModel>[]
          : folders;
      _sortList(filteredFolders, '/');
      _sortList(filteredFiles, '/');
      return [...filteredFolders, ...filteredFiles];
    } catch (e) {
      debugPrint('[Z3nF113] system root shell listing failed: $e');
      return null;
    }
  }

  /// "ciphertext Physical Path"-> UI ** Display ** Path (decrypted paragraph by paragraph, retained as failed paragraph).
  ///
  /// Conflict scene (same name as recreated directory), plainNameClash entry
  /// Straight to the physical path (e.g. `/DCIM/jX0p4...`) where the crumbs show a string of encrypts.
  /// The paragraph after mount root by mount point `decryptDirName` returns the specified name (capable of cross-checking)
  /// Decrypted only by ordinary express paragraph retained as it is, structure (number of paragraphs) unchanged.
  ///
  /// - ** Only for display**: Navigation/operation must continue with the physical path - Virtual path will be used
  /// `resolvePhysicalPath` 's "Expected Existence" short-circuit resolution to the specified directory.
  String cryptDisplayPath(String path) {
    if (path.isEmpty || !path.startsWith('/') || !_cryptMountsLoaded) {
      return path;
    }
    for (final mount in _cryptMountPoints) {
      if (mount.isSandboxMode || mount.isRemote) continue;
      if (!mount.containsPath(path)) continue;
      final base = p.normalize(mount.physicalPath);
      final rel = p.normalize(path) == base
          ? ''
          : p.normalize(path).substring(base.length);
      final segs = rel.split('/').where((s) => s.isNotEmpty).toList();
      final displaySegs = <String>[];
      for (final seg in segs) {
        var name = seg;
        try {
          if (CryptOperations.isCipherDirName(seg, mount)) {
            name = mount.crypt.decryptDirName(seg);
          }
        } catch (_) {}
        displaySegs.add(name);
      }
      return base == '/'
          ? '/${displaySegs.join('/')}'
          : '$base/${displaySegs.join('/')}';
    }
    return path;
  }

  /// Convert CryptFileEntry to FileItemModel
  FileItemModel _cryptEntryToFileItem(CryptFileEntry entry) {
    final entity = entry.isDirectory
        ? Directory(entry.physicalPath)
        : File(entry.physicalPath);
    return FileItemModel(
      entity: entity,
      name: entry.name,
      // - Virtual path in case of an explicit conflict with the same name (e.g. a camera recreates the same specified directory next to a encrypted directory)
      // Collapse with the true path of the specified entry and resolvePhysicalPath's "expressly existing"
      // Short circuit allows both entries to open an explicit directory.
      // Content Disappeared". Right up to physicalPath: Physical path must be in mount point, browsing layer
      // The encoded contents are no longer "shielded" by the same list.
      path: entry.plainNameClash ? entry.physicalPath : entry.virtualPath,
      isDirectory: entry.isDirectory,
      size: entry.size,
      modified: entry.modified,
      isEncrypted: entry.isEncrypted,
    );
  }

  /// Maps the remote encrypted directory enumerator entry ([CryptFileEntry]) into the available [FileItemModel].
  ///
  /// [path] with decrypted virtual path (`cryptremote://{connId}|{serverEncryptedPath}`),
  /// [remoteSource] Repository** (Rename/delete direct for writing), [isEncrypted]
  /// Mark as real to repeat the browsing page and decrypt context menu.
  FileItemModel _cryptRemoteEntryToFileItem(CryptFileEntry entry, CryptMountPoint mount) {
    final serverPath = mount.virtualToRemoteServerPath(entry.physicalPath);
    final remote = RemoteFileItem(
      name: p.basename(serverPath),
      path: serverPath,
      isDirectory: entry.isDirectory,
      size: entry.size,
      modified: entry.modified,
    );
    final stub = entry.isDirectory
        ? Directory(entry.physicalPath)
        : File(entry.physicalPath);
    return FileItemModel(
      entity: stub,
      name: entry.name,
      path: entry.physicalPath,
      isDirectory: entry.isDirectory,
      size: entry.size,
      modified: entry.modified,
      remoteSource: remote,
      // - Can't be constant True: there may be an entry in a remote encryption directory** that is no longer encrypted**
      // (exactly decrypted and rewritten, or hand-drawn to normal files in the directory)
      // These entries also show the hysteria and only provide "decryption" -- a point that inevitably fails to decrypt and cannot be encrypted again.
      // Based on decryption at the time of the count ([RemoteCryptDirectoryLister] has been verified by name).
      isEncrypted: entry.isEncrypted,
    );
  }

  /// Encrypt file temporary decryption directory
  static const String _cryptTempDirName = 'crypt_temp';

  /// Determines whether the file is video or audio
  bool _isVideoOrAudio(String path) {
    final lower = path.toLowerCase();
    const videoExts = ['.mp4', '.mkv', '.avi', '.mov', '.flv', '.wmv', '.webm', '.m4v', '.ts', '.mpg', '.mpeg'];
    const audioExts = ['.mp3', '.aac', '.wav', '.flac', '.ogg', '.m4a', '.wma', '.opus', '.ape', '.aiff'];
    for (final ext in videoExts) {
      if (lower.endsWith(ext)) return true;
    }
    for (final ext in audioExts) {
      if (lower.endsWith(ext)) return true;
    }
    return false;
  }

  /// Replace the item in [paths] equals [currentPath] with [currentDisplayPath].
  ///
  /// The list of brothers contains ** Original Path ** and the viewer's imagePath has been redacted by decrypting links
  /// Overflow address - does not replace `indexOf` and the current page is misdefined to 0.
  static List<String> _withCurrentReplaced(
    List<String> paths,
    String currentPath,
    String currentDisplayPath,
  ) {
    final out = List<String>.of(paths);
    final i = out.indexOf(currentPath);
    if (i != -1) out[i] = currentDisplayPath;
    return out;
  }

  /// Deciding whether the file is a image (for "encrypted photo flow decrypt URL" branch)
  bool _isImage(String path) {
    final lower = path.toLowerCase();
    const imageExts = [
      '.jpg', '.jpeg', '.png', '.gif', '.bmp', '.webp',
      '.heic', '.heif', '.avif', '.svg', '.tiff', '.tif',
    ];
    for (final ext in imageExts) {
      if (lower.endsWith(ext)) return true;
    }
    return false;
  }

  /// Collect the absolute path of images in the Current Tab Directory as a ImageViewerScreen brother list,
  /// Have the viewer get a full list as soon as he comes in, without having to sweep his own directory.
  ///
  /// `folderVideoItems` co-source with video branch (all with `activeTab.currentFiles`).
  /// returns null to **unable to construct** by returning the viewer to its own directory scan:
  /// - Remote tab (`f.path` is a remote relative path that does not match local `currentPath`)
  /// - There is no current file in the list (opened from non-dir entry such as "Recent / Collection / Search Results")
  /// - Encryption entries exist but streaming servers are not ready (getStreamUrl will degrade into a cryptographic path)
  ///
  /// [currentPath] must be ** original path not decrypted** to locate the current entry in the list;
  /// [currentDisplayPath] is the renderable address that will eventually be handed over to the viewer and will be replaced when it succeeds.
  CryptImageSiblings? _siblingImagePathsInCurrentTab(
    String currentPath, {
    String? currentDisplayPath,
  }) {
    if (activeTab.isRemote) return null;
    final paths = <String>[];
    final names = <String>[];
    var found = false;
    for (final f in activeTab.currentFiles) {
      if (f.isDirectory) continue;
      // Type-judgment displayPath (the path for the cryptremote entry is a code name and an extension is not available).
      if (!_isImage(f.displayPath)) continue;
      // - Encryption entry (including `cryptremote://` virtual path)** must be left** and converted to flow
      // Decrypt URL: The old "incarcerated" filters the entire encrypted image.
      //"1 of 1" can't slide right and left; instead of turning URL, the viewer will fail to decode with a coded path.
      final isCrypt = f.isEncrypted || f.path.startsWith('cryptremote://');
      // The rest of the virtual path (remote:// /content://...) needs to be downloaded before it can be rendered.
      if (!isCrypt && f.path.contains('://')) continue;
      if (isCrypt) {
        // - Collect only when the current server is ready: getStreamUrl returns the password as it is when the port is empty
        // The path, the list of non-reflectionable items is worse -- rather than take it, return a single one.
        if (!CryptStreamServer.instance.isRunning) continue;
        paths.add(CryptStreamServer.instance.getStreamUrl(f.path));
      } else {
        paths.add(f.path);
      }
      names.add(f.name);
      if (f.path == currentPath) found = true;
    }
    if (!found) return null;
    // Replace the current entry with a known **reflexable address** otherwise the viewer `indexOf(imagePath)` is not matched,
    // The current page is misset to 0 (for reasons see [_withCurrentReplaced]).
    return CryptImageSiblings(
      currentDisplayPath == null
          ? paths
          : _withCurrentReplaced(paths, currentPath, currentDisplayPath),
      names,
    );
  }

  /// Retrieve encrypted files temporarily decrypt directory path
  ///
  /// Test injection point [cryptTempRootOverride] with the same name directory below it when non-null
  /// Makes the regression test not dependent on a platform channel of `path_provider`.
  Future<String> _getCryptTempDir() async {
    final override = cryptTempRootOverride;
    final String basePath;
    if (override != null) {
      basePath = override;
    } else {
      basePath = (await getTemporaryDirectory()).path;
    }
    final cryptTempDir = Directory(p.join(basePath, _cryptTempDirName));
    if (!await cryptTempDir.exists()) {
      await cryptTempDir.create(recursive: true);
    }
    return cryptTempDir.path;
  }

  /// Registered "late clean" temporary decryption.
  ///
  /// Explicit copy temporarily decrypted** cannot be deleted immediately**: `Open` simply gives the file to the system installer /
  /// External application, when the other party reads unknown and immediately deletes "installation wrap failed/ external application blank".
  /// But also ** Can't keep **: An explicit copy lying in a cache long enough to be encrypted for nothing.
  /// The compromise is "delay [Duration] after opening" to delete "+Application full directory cleanup double insurance on startup.
  final Map<String, Timer> _cryptTempCleanupTimers = {};

  /// Register a temporary decryption file and delete it automatically later.
  void _scheduleCryptTempCleanup(String tempPath, {Duration? delay}) {
    final effectiveDelay =
        delay ?? cryptTempCleanupDelayOverride ?? const Duration(minutes: 5);
    _cryptTempCleanupTimers.remove(tempPath)?.cancel();
    _cryptTempCleanupTimers[tempPath] = Timer(effectiveDelay, () async {
      _cryptTempCleanupTimers.remove(tempPath);
      try {
        final f = File(tempPath);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    });
  }

  /// Write ** Complete Decrypt** [physicalPath] (ciphertext entity on disk) under `crypt_temp/`,
  /// Returns temporary file path (file name decrypted true name to make sure extension is correct); failed to return null.
  ///
  /// Extracted for two repeats: built-in player/viewer link ([_decryptCryptFileIfNeeded])
  /// Link with "Deliver to System Installer / External Application" ([_materializeLocalCryptFile]).
  ///
  /// [onProgress] to show progress on the "wait before opening" link.
  /// User considers no point; [onError] is a caller that can't be separated from "dissolved but the file does not exist."
  Future<String?> _decryptToCryptTemp(
    CryptMountPoint mount,
    String physicalPath,
    String realName, {
    void Function(int bytes, int total)? onProgress,
    void Function(Object error)? onError,
  }) async {
    try {
      final physicalFile = File(physicalPath);
      if (!await physicalFile.exists()) {
        debugPrint('[Z3nF113] Crypt file not found: $physicalPath');
        // Pass a specified name instead of a cryptic name: this string appears in the user's failed hint
        onError?.call(realName);
        return null;
      }

      // Decrypt to Temporary Directory
      final tempDirPath = await _getCryptTempDir();
      // Use decrypted real filenames as temporary filenames (ensuring the extension to be correct for player recognition)
      final tempFilePath = p.join(
        tempDirPath,
        '${DateTime.now().millisecondsSinceEpoch}_$realName',
      );

      final cryptFile = await CryptFile.open(physicalPath, mount.crypt,
          mode: CryptFileMode.read);
      final tempFile = File(tempFilePath);
      final raf = await tempFile.open(mode: FileMode.write);
      try {
        // Streaming segment deciphers to temporary files and avoids a one-time reading of large files into memory OOM
        const chunkSize = 256 * 1024; // 256KB
        var offset = 0;
        final decryptedSize = cryptFile.length;
        onProgress?.call(0, decryptedSize);
        while (offset < decryptedSize) {
          final toRead = (offset + chunkSize > decryptedSize)
              ? decryptedSize - offset
              : chunkSize;
          final data = await cryptFile.read(offset, toRead);
          await raf.writeFrom(data);
          offset += data.length;
          onProgress?.call(offset, decryptedSize);
        }
      } finally {
        await raf.close();
        await cryptFile.close();
      }

      debugPrint('[Z3nF113] Decrypted crypt file to temp: $tempFilePath');
      return tempFilePath;
    } catch (e) {
      debugPrint('[Z3nF113] Failed to decrypt crypt file: $e');
      onError?.call(e);
      return null;
    }
  }

  /// Clear encrypted files for temporary decryption (call on application startup)
  Future<void> clearCryptTempFiles() async {
    try {
      final tempDirPath = await _getCryptTempDir();
      final tempDir = Directory(tempDirPath);
      if (await tempDir.exists()) {
        await for (final entity in tempDir.list()) {
          try {
            await entity.delete(recursive: true);
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// Decrypt to a temporary directory and return the temporary file path if the file is in an encrypted mount point; otherwise it returns the original path
  ///
  /// Used to decrypt to temporary files when opening encrypted files and then open with built-in viewers/ players.
  /// For video and audio files, returns streaming URL to achieve decryption while playing.
  Future<String> _decryptCryptFileIfNeeded(String path) async {
    // Shortcut Path: **The real existence on disk** without RCLONE magic head->is a regular file.
    // Most open operations walk here and avoid parsing the mount point/ scan directory for each unrelated file
    // (The root directory mount points fallback the whole image, and this short path is a shield for performance and correctness).
    if (await File(path).exists() && !await _isEncryptedPhysicalFile(path)) {
      return path;
    }

    await _ensureCryptMountsLoaded();
    var mount = _findCryptMountForPath(path);

    // In the bottom one: Path is ** Virtual (decrypted) ** and there is no disk, so you can't judge with magic.
    // If the directory in which it is located does indeed have a ciphertext (typically: in situ encryption takes place in a root directory that is not allowed)
    // The directory will be temporarily mounted; otherwise these files will never open/unrun.
    mount ??= await _ephemeralMountForDir(p.dirname(path));
    // B: The parent directory itself may not exist (it itself is an encrypted directory with a ciphertext name on the disk).
    // Retrospective of the ancestry directories.
    mount ??= await _ancestorCryptMountFor(path);

    // Second: The file itself is a confidential entity (with RCLONE header), although the directory has not yet been created
    // Mount Point (e.g. just imported OpenList encryption files into a new directory).
    // Try decrypting temporary mount points with the main password configured in "encrypted settings".
    // Avoid sending messages directly to the player/viewer.
    if (mount == null && await _isEncryptedPhysicalFile(path)) {
      mount = await _buildMasterMountFor(p.dirname(path));
    }
    if (mount == null) return path;

    // Parsing the real physical path.
    // - Unable to use virtualToPhysical: "Filename Encoding/ Encryption Suffix" configuration when mount point
    // When the file was not encrypted (OpenList empty vs local. bin, or vice versa),
    // The reencrypted obtained name does not exist on disk, resulting in the failure of all subsequent opening/playing.
    // resolvePhysicalPath contains a scan of the bottom of the directory and an inverse calculation with CryptDirectoryLister.
    final physicalPath = await mount.resolvePhysicalPath(path);

    // - Only authentic encrypted files (with RCLONE head) are decrypted/streamed.
    // If ordinary files that have been decrypted remain in the encrypted mount point directory, they will be misconstrued as encrypted before:
    // The photo branch returned to its path (so the image has always been normal) due to CryptFile.open error.
    // But the audio video branch returns directly to streaming URL, and the server decrypts decryption files->.
    // Data mess 404-> built-in player cannot play (third party directly reads files so normal).
    final encryptedPhysical = await _isEncryptedPhysicalFile(physicalPath);
    debugPrint('[Z3nF113] crypt open: virtual=$path physical=$physicalPath encrypted=$encryptedPhysical');
    if (!encryptedPhysical) {
      // Unencrypted: Priority is given to returning the actual path on disk and never to the non-existent virtual path
      // (or the image viewer/ player gets an empty path - > black screen/not play)
      if (await File(path).exists()) return path;
      if (await File(physicalPath).exists()) return physicalPath;
      return path;
    }

    // Deleting the real file name. The password may not be extended at all (e.g. OpenList with an empty cryptography).
    // Subsequent type judgements and provisional filenames must be based on real file names, otherwise they will be misjudged as "unknown format".
    String realName;
    try {
      realName = mount.crypt.decryptFileName(p.basename(physicalPath));
    } catch (_) {
      realName = p.basename(path);
    }

    // For video, audio, images, a single stream decrypt URL (with the same set of proven tubes as audio videos).
    // So encrypt the image with a HTTP stream of Decrypt Byte to avoid "full decryption to temporary file."
    // An empty path or an incorrect temporary file in some devices/formats leads to the rendering of a black screen.
    // - The current server will be degraded to "return virtual path" (not available on disk) if not activated.
    // The player/viewer must fail, so it's important to make sure that the isRunning is here, otherwise we take a complete decryption.
    if ((_isVideoOrAudio(realName) || _isImage(realName)) &&
        CryptStreamServer.instance.isRunning) {
      try {
        final streamUrl = CryptStreamServer.instance.getStreamUrl(path);
        debugPrint('[Z3nF113] Using stream URL for crypt media: $streamUrl');
        return streamUrl;
      } catch (e) {
        debugPrint('[Z3nF113] Failed to get stream URL, falling back to full decrypt: $e');
      }
    }

    final tempFilePath = await _decryptToCryptTemp(mount, physicalPath, realName);
    if (tempFilePath == null) return path;
    // The built-in viewer (text / file / archive...) will read this temporary file directly, so only the register here.
    // ** Delayed cleanup**, never deleted immediately; application started with a full list to clear the bottom.
    _scheduleCryptTempCleanup(tempFilePath);
    return tempFilePath;
  }

  /// Place ** local encrypted file** as a real file path on disk for "to the system installer /
  /// External application / built-in viewer's link use.
  ///
  /// Division of Work with [_decryptCryptFileIfNeeded]:
  /// - [_decryptCryptFileIfNeeded] Header ** Internal Player / Viewer**: Audio Video and image Return
  /// Fluid decrypting URL (by-line decryption broadcast), with the remaining types completely decrypted to temporary files;
  /// - This method is for pre-release branches in [openFile]** by extension** (APK installation, external)
  /// Open, built-in viewer. These branches must first get a real file: from crypt view
  /// `path` is a virtual explicit path that only exists in the view** (ciphertext on disk), which is given directly
  /// Installer/external application is "file non-existent" -- typical symptoms are ** in situ encrypted apk dots
  /// No-bomber**.
  ///
  /// - Audio Video / images All Back **: They already have a special flow link, and they're lost to the entity.
  /// By-line broadcast capability, full decryption for nothing.
  ///
  /// Three optional callbacks (all for "waiting to see," without changing any behavior):
  /// - [onSlowPath]: Confirms that ** is not an existing normal file on disk (i. e. may have to mount point parsing / Scrypt/
  /// Full decryption is immediately returned -- caller accordingly** delay** ejects a hint of progress;
  ///- [onProgress]: Decrypt to the byte progress of a temporary file;
  /// - [onDecryptFailed]: Decrypt is required, but decryption failed (code/salt inconsistent, code missing, IO error).
  Future<String> _materializeLocalCryptFile(
    String path, {
    VoidCallback? onSlowPath,
    void Function(int bytes, int total)? onProgress,
    void Function(Object error)? onDecryptFailed,
  }) async {
    // Shortcut path: The disk is real and does not contain a RCLONE magic header -> plain file, zero extra charge
    if (await File(path).exists() && !await _isEncryptedPhysicalFile(path)) {
      return path;
    }

    await _ensureCryptMountsLoaded();
    var mount = _findCryptMountForPath(path);
    mount ??= await _ephemeralMountForDir(p.dirname(path));
    mount ??= await _ancestorCryptMountFor(path);
    if (mount == null && await _isEncryptedPhysicalFile(path)) {
      mount = await _buildMasterMountFor(p.dirname(path));
    }
    if (mount == null) return path;

    final physicalPath = await mount.resolvePhysicalPath(path);
    if (!await _isEncryptedPhysicalFile(physicalPath)) {
      // Unencrypted: Priority is given to returning the actual path on disk and never to the non-existent virtual path
      if (await File(path).exists()) return path;
      if (await File(physicalPath).exists()) return physicalPath;
      return path;
    }

    String realName;
    try {
      realName = mount.crypt.decryptFileName(p.basename(physicalPath));
    } catch (_) {
      realName = p.basename(path);
    }
    // Audio Video / image: Fluid Link to [_decryptCryptFileIfNeeded]
    if (_isVideoOrAudio(realName) || _isImage(realName)) return path;

    // Confirmed full decryption** -- it's only from here that we can say, "Let the user see the progress."
    // Put it deliberately after the audio/photos are released: these two types of flow, without this wait, should not be a hint for them.
    onSlowPath?.call();

    final tempFilePath = await _decryptToCryptTemp(
      mount,
      physicalPath,
      realName,
      onProgress: onProgress,
      onError: onDecryptFailed,
    );
    if (tempFilePath == null) return path;
    _scheduleCryptTempCleanup(tempFilePath);
    return tempFilePath;
  }

  /// Progress hint for opening an encrypted file** Delays ** Threshold: Decrypting faster than it is not worth disturbing the user.
  static const Duration kCryptOpenFeedbackDelay = Duration(milliseconds: 260);

  /// Progress hint** Shortest visible duration**: At least this long as you've seen your face.
  ///
  /// There's not gonna be a flash of '40s and disappearing' -- it's more like a failure than a lack of hint.
  static const Duration kCryptOpenFeedbackMinVisible = Duration(milliseconds: 450);

  /// [openFile] Special: Change "silent decryption wait" to ** user can see **.
  ///
  /// Background: Full silence prior to landing (scrypt + full decryption of large files for several seconds). User call.
  /// Apk in the safe, nothing happened on the screen, thought it was missing and quit the page to do something else...
  /// Can't find anyone when the installer pops up.
  ///
  /// Three constants. (Don't break it when you change here):
  /// 1. ** Delays** ([kCryptOpenFeedbackDelay]): Normal / small files completed instantaneously,
  /// Shouldn't flash a mask;
  /// 2. ** Stay at least once it appears** [kCryptOpenFeedbackMinVisible];
  /// 3. ** Failure to return `null`**: Caller** must suspend ** follow-up action - never take a path that does not exist
  /// To the installer / to the external application (which turns into "installation of wrapping failed" which is mistaken for it to be broken).
  ///
  /// When no localisations (unusual non-UI calls) ** are degraded to quiet but functional**
  /// Never hangs the door for "wanting a hint."
  Future<String?> _materializeLocalCryptFileWithFeedback(
    BuildContext context,
    String path,
  ) async {
    String? resolved;
    try {
      resolved = L10n.of(context).vault_decrypt_open_progress;
    } catch (_) {
      resolved = null;
    }
    if (resolved == null) {
      var failed = false;
      final landed = await _materializeLocalCryptFile(
        path,
        onDecryptFailed: (_) => failed = true,
      );
      return failed ? null : landed;
    }
    // Upgraded to non-empty final for safe capture of the next closed package (which can no longer rely on flow analysis upgrades)
    final message = resolved;

    NavigatorState? navigator;
    try {
      navigator = Navigator.of(context, rootNavigator: true);
    } catch (_) {
      navigator = null;
    }

    final progress = ValueNotifier<double?>(null);
    var armed = false; // Confirmed full decryption
    var shown = false; // The mask really shows up.
    DateTime? shownAt;
    Timer? armTimer;
    Object? failure;
    // Fukure: Release notifier before waiting for it, or during animation.
    // If reconstruction takes place, it will be used to release the unifier (debug assertion / white screen).
    Future<void>? dialogClosed;

    void arm() {
      armed = true;
      if (shown || navigator == null) return;
      armTimer ??= Timer(kCryptOpenFeedbackDelay, () {
        if (shown || navigator == null || !navigator.mounted) return;
        if (!context.mounted) return;
        shown = true;
        shownAt = DateTime.now();
        dialogClosed = showDialog<int>(
          context: context,
          barrierDismissible: false,
          builder: (_) => PopScope(
            canPop: false, // The system returns key can't take off the decryption mask.
            child: ValueListenableBuilder<double?>(
              valueListenable: progress,
              builder: (_, value, _) =>
                  ProgressOverlay(message: message, value: value),
            ),
          ),
        ).then((_) {});
      });
    }

    String? landed;
    try {
      landed = await _materializeLocalCryptFile(
        path,
        onSlowPath: arm,
        onDecryptFailed: (error) => failure = error,
        onProgress: (bytes, total) {
          if (!armed) return;
          progress.value = total > 0 ? (bytes / total).clamp(0.0, 1.0) : null;
        },
      );
    } finally {
      armTimer?.cancel();
      if (shown && navigator != null && navigator.mounted) {
        // You've already shown your face-- a minimum reading time to avoid the "several milliseconds" disappearing.
        final elapsed = DateTime.now().difference(shownAt!);
        if (elapsed < kCryptOpenFeedbackMinVisible) {
          await Future<void>.delayed(kCryptOpenFeedbackMinVisible - elapsed);
        }
        shown = false;
        if (navigator.mounted) navigator.pop();
        final closed = dialogClosed;
        if (closed != null) await closed;
      }
      progress.dispose();
    }

    if (failure != null) {
      // The failure hint is placed after the mask closes: otherwise, it will be pressed by the barrier of the dialogue box and the user will not see it at all
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).vault_decrypt_open_failed('$failure')),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return null;
    }
    return landed;
  }

  /// Test injection point: presses the waiting period for "delayed cleanup" to milliseconds so that it can be asserted that the cleanup really happened.
  @visibleForTesting
  static Duration? cryptTempCleanupDelayOverride;

  /// Test injection point: the public entrance to [openFile] for local encrypted files.
  ///
  /// This step relies on `BuildContext` in the [openFile] (to push viewer/ "open mode");
  /// Single measure is not able to drive those UI branches, so the site itself is exposed separately for validation
  /// "Crypt view's virtual explicit path - > real files on disk" constant.
  ///
  /// Three returns to [_materializeLocalCryptFile], one by one, used to nail "waiting before opening"
  /// Must be observable: the normal file** should not ** trigger [onSlowPath] (otherwise it would have been white bullet tip).
  /// Encrypted files must be triggered and progress images increased to 100%, failed [onDecryptFailed].
  @visibleForTesting
  Future<String> materializeLocalCryptFileForTest(
    String path, {
    VoidCallback? onSlowPath,
    void Function(int bytes, int total)? onProgress,
    void Function(Object error)? onDecryptFailed,
  }) =>
      _materializeLocalCryptFile(
        path,
        onSlowPath: onSlowPath,
        onProgress: onProgress,
        onDecryptFailed: onDecryptFailed,
      );

  /// Determines whether physical files are authentic rclone/OpenList encrypted files (file header RCLONE mogic)
  Future<bool> _isEncryptedPhysicalFile(String physicalPath) =>
      CryptOperations.isEncryptedFile(physicalPath);

  /// Construct a temporary (non-persistent) mount point for [dir] with the main password configured in "encrypted settings".
  ///
  /// Only for the scene where "encrypted content does exist in the directory, but the directory should not build a permanent mount point":
  /// For example, files are encrypted in their original root directory or OpenList encryption file is imported into a completely new directory.
  /// Result saved by directory cache ([_ephemeralCryptMounts]) to avoid running again every time opened
  Future<CryptMountPoint?> _buildMasterMountFor(String dir) async {
    try {
      final config = await _cryptConfigFor(dir);
      if (config == null) return null;
      return await _buildMountForDir(dir, config);
    } catch (_) {
      return null;
    }
  }

  /// mount point with a given configuration [dir] constructed (or restored to cache) and registered to the current decryption server.
  Future<CryptMountPoint?> _buildMountForDir(
    String dir,
    RcloneCryptConfig config,
  ) async {
    final cached = _ephemeralCryptMounts[dir];
    if (cached != null) return cached;
    try {
      final mount = CryptMountPoint(
        physicalPath: dir,
        config: config,
        name: p.basename(dir),
      );
      // Synchronize registration to a stream decryption server, otherwise sound video gets stream URL backend not found
      // The mount point will be direct 404.
      try {
        await CryptStreamServer.instance.ensureInitialized();
        CryptStreamServer.instance.registerMount(mount);
      } catch (_) {}
      // Cache Reuse: CryptMountPoint construction has run once
      _ephemeralCryptMounts[dir] = mount;
      return mount;
    } catch (_) {
      return null;
    }
  }

  /// parsing the play of remotely encrypted files URL: `cryptremote://...`-> Local Current Decrypt URL.
  ///
  /// If a remote mount point is not registered (e. g. just connected, not refresh), immediately constructed and registered on the registration form.
  Future<String?> _resolveRemoteCryptStreamUrl(String virtualPath) async {
    try {
      await CryptStreamServer.instance.ensureInitialized();
      // When the server doesn't get the port, getStreamUrl returns to cryptremote://... and the player gets it.
      // Non-http addresses fail silently (to get a playpage but not download at all). This is an obvious void and a miscalculation.
      if (CryptStreamServer.instance.port == null) {
        debugPrint('[Z3nF113] Failed to resolve remote encryption stream URL: streaming server not started');
        return null;
      }
      var mount = CryptStreamServer.instance.findRemoteMount(virtualPath);
      if (mount == null) {
        mount = await _buildRemoteMountForPath(virtualPath);
        if (mount == null) return null;
        CryptStreamServer.instance.registerRemoteMount(mount);
      }
      final url = CryptStreamServer.instance.getStreamUrl(virtualPath);
      if (!url.startsWith('http://') && !url.startsWith('https://')) {
        debugPrint('[Z3nF113] Failed to resolve remote encryption stream URL: invalid URL $url');
        return null;
      }
      return url;
    } catch (e) {
      debugPrint('[Z3nF113] Failed to resolve remote encryption stream URL: $e');
      return null;
    }
  }

  /// Determines whether the backend real path [serverPath] landed in a connected remote encryption directory
  /// (equivalent or sub-directories)
  ///
  /// Use remote page browsing to automatically switch the encrypted directory to a client decryption view.
  ///
  /// [includeAuto] Whether to count the records generated by "automatic association":
  /// - Click the "Auto-associated Remote Encryption File" switch on page rewrite view -- these when the switch closes
  /// Register has been recycled (see [CryptAutoEncryptService.setAutoAssociateRemote]).
  /// Shouldn't be displayed as an encrypted directory even if there are residues;
  /// - Manual association is a user's visible action, not related to the switch, always counting.
  Future<bool> _isUnderRemoteCryptDir(
    String connId,
    String serverPath, {
    bool includeAuto = true,
  }) async {
    final record = await _remoteCryptRecordFor(connId, serverPath);
    if (record == null) return false;
    return includeAuto || !record.isAuto;
  }

  /// returns [serverPath] 's associated remote encryption directory record (in itself, root or in its subdirectories)
  //_Other Organiser
  Future<RemoteCryptDirRecord?> _remoteCryptRecordFor(
    String connId,
    String serverPath,
  ) async {
    if (connId.isEmpty || serverPath.isEmpty) return null;
    if (serverPath.startsWith('remote://') ||
        serverPath.startsWith('cryptremote://')) {
      return null;
    }
    try {
      final records = await CryptMountService.loadRemoteEncryptedDirs();
      final normalized = CryptMountService.normalizePosix(serverPath);
      for (final r in records) {
        if (r.connId != connId) continue;
        if (normalized == r.serverPath ||
            normalized.startsWith('${r.serverPath}/')) {
          return r;
        }
      }
    } catch (_) {}
    return null;
  }

  /// parsing/constructing by Virtual Path (`cryptremote://{connId}|{serverEncryptedPath}`)
  /// Remote encryption mount point. The password is retrieved by the file id recorded on the registration form, defaulting by the current default master password.
  Future<CryptMountPoint?> _buildRemoteMountForPath(String virtualPath) async {
    try {
      if (!virtualPath.startsWith('cryptremote://')) return null;
      final rest = virtualPath.substring('cryptremote://'.length);
      final barIdx = rest.indexOf('|');
      if (barIdx < 0) return null;
      final connId = rest.substring(0, barIdx);
      final serverPath = rest.substring(barIdx + 1);
      if (connId.isEmpty || serverPath.isEmpty) return null;

      final records = await CryptMountService.loadRemoteEncryptedDirs();
      final normalized = CryptMountService.normalizePosix(serverPath);
      RemoteCryptDirRecord? match;
      for (final r in records) {
        if (r.connId == connId &&
            (normalized == r.serverPath ||
                normalized.startsWith('${r.serverPath}/'))) {
          match = r;
          break;
        }
      }

      RcloneCryptConfig? config;
      final profileId = match?.profileId;
      if (profileId != null && profileId.isNotEmpty) {
        final profile = await CryptProfileService.instance.byId(profileId);
        config = profile?.toConfig();
      }
      config ??= await VaultCryptService.instance.getMasterConfig();
      if (config == null) return null;

      return CryptMountPoint.remote(
        connId: connId,
        basePath: match?.serverPath ?? serverPath,
        config: config,
        profileId: match?.profileId,
        name: match?.name,
      );
    } catch (e) {
      debugPrint('[Z3nF113] Failed to build remote encryption mount point: $e');
      return null;
    }
  }

  /// Open remote encryption file: by decrypted real filename type, route to built viewer/player.
  Future<void> _openRemoteCryptFile(
    BuildContext context,
    String virtualPath, {
    List<String>? siblingPaths,
    List<String>? siblingNames,
  }) async {
    final streamUrl = await _resolveRemoteCryptStreamUrl(virtualPath);
    if (streamUrl == null) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).vault_remote_crypt_open_failed),
          ),
        );
      }
      return;
    }
    final realName = _remoteCryptRealName(virtualPath);
    final mime = lookupMimeType(realName) ?? '';
    if (!context.mounted) return;

    if (mime.startsWith('image/')) {
      // Bros list: preferred from the caller (encrypted directory browser knows its entries);
      // If you don't send it, go back to the current tab directory -- and go this way when the page opens a remote encrypted file.
      final siblings =
          (siblingPaths != null && siblingPaths.isNotEmpty)
              ? CryptImageSiblings(
                  _withCurrentReplaced(siblingPaths, virtualPath, streamUrl),
                  siblingNames ?? const [],
                )
              : _siblingImagePathsInCurrentTab(
                  virtualPath,
                  currentDisplayPath: streamUrl,
                );
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => ImageViewerScreen(
            imagePath: streamUrl,
            streamUrl: streamUrl,
            siblingPaths: siblings?.paths,
            siblingNames: siblings?.names,
          ),
        ),
      );
      return;
    }
    if (mime.startsWith('video/')) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => VideoPlayerScreen(videoPath: streamUrl, isRemote: true),
        ),
      );
      return;
    }
    if (mime.startsWith('audio/')) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => AudioPlayerScreen(
            audioPath: streamUrl,
            title: p.basenameWithoutExtension(realName),
            isRemote: true,
          ),
        ),
      );
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(L10n.of(context).vault_remote_crypt_unsupported)),
    );
  }

  /// Decrypt the real filename of a remote encrypted file (for judgement type)
  String _remoteCryptRealName(String virtualPath) {
    final sep = virtualPath.indexOf('|');
    final serverPath = sep < 0 ? virtualPath : virtualPath.substring(sep + 1);
    final base = p.basename(serverPath);
    try {
      final mount = CryptStreamServer.instance.findRemoteMount(virtualPath);
      if (mount != null) {
        return mount.crypt.decryptFileName(base);
      }
    } catch (_) {}
    return base;
  }

  /// `cryptremote://{connId}|{serverPath}` entry** is really a ciphertext **.
  ///
  /// Determines whether a name can be decrypted by the mount point
  /// [RemoteCryptDirectoryLister] for the same set of signals, zero network charges: able to travel back and forth to - ciphertext;
  /// Can't - it's a plain file in an encrypted directory** (decrypt the text from where it was written, or by hand of the user)
  //, should be opened on a normal remote file instead of hard copying.
  ///
  /// Retrieval conservatively when the mount point is not registered: using the original message link, failure has also been clearly misreported.
  bool _remoteCryptPathIsCiphertext(String virtualPath) {
    try {
      final mount = CryptStreamServer.instance.findRemoteMount(virtualPath);
      if (mount == null) return true;
      final serverPath = mount.virtualToRemoteServerPath(virtualPath);
      final base = p.posix.basename(serverPath);
      if (base.isEmpty) return true;
      return CryptOperations.isCipherFileName(base, mount) ||
          CryptOperations.isCipherDirName(base, mount);
    } catch (_) {
      return true;
    }
  }

  /// `cryptremote://{connId}|{serverPath}` → `remote://{connId}|{serverPath}`。
  static String _asPlainRemotePath(String virtualPath) =>
      'remote://${virtualPath.substring('cryptremote://'.length)}';

  /// Test infusion point: decrypt the temporary root of the directory. Use it when not non-null (for example, a temporary directory of the system),
  /// Real machine defaulted on `Z3nF113/.crypt_tmp/<milliseconds>`.
  static String? cryptTempRootOverride;

  /// Remote Encrypted Temporary Directory (for local drop-down files at encryption upload)
  Future<Directory> _cryptTmpDir() async {
    final dir = Directory(
      cryptTempRootOverride ??
          '/storage/emulated/0/Z3nF113/.crypt_tmp/${DateTime.now().millisecondsSinceEpoch}',
    );
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  /// Default local drop directory for remote decrypting.
  /// - [replaceRemote]=false (pure download retained locally): landed in shared root `RemoteDecrypted`, maintained old behavior, file retention.
  /// - [replaceRemote]=true (decrypted + rewrite replacement service original): Locally specified only ** in transit**,
  /// Use per-op subdirectories to clean up the entire directory (see `decryptRemoteInPlace` finally).
  /// Test the injection point [cryptTempRootOverride] redirects its roots to a temporary directory.
  String _remoteDecryptDefaultTarget(bool replaceRemote) {
    final base = cryptTempRootOverride != null
        ? p.join(cryptTempRootOverride!, 'RemoteDecrypted')
        : '/storage/emulated/0/Z3nF113/RemoteDecrypted';
    if (!replaceRemote) return base;
    return p.join(base, '${DateTime.now().millisecondsSinceEpoch}');
  }

  /// The current remote encryption tab corresponds to the mount point (constructed as required).
  Future<CryptMountPoint?> _activeCryptRemoteMount() async {
    if (!activeTab.isCryptRemote) return null;
    return CryptStreamServer.instance.findRemoteMount(activeTab.currentPath) ??
        await _buildRemoteMountForPath(activeTab.currentPath);
  }

  /// Encryption upload: local explicit files/ directories are encrypted and uploaded to the current remote encryption directory (cryptremote://).
  ///
  /// Filename is encrypted as a password, the content of which is uploaded via rclone Crypt encrypted stream and only ciphertext is stored on the server.
  Future<void> encryptUploadToRemoteCrypt(
    List<String> localPaths, {
    BuildContext? context,
    void Function(String name, double progress)? onProgress,
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    if (!activeTab.isCryptRemote || activeTab.remoteClient == null) return;
    final mount = await _activeCryptRemoteMount();
    if (mount == null) return;
    final client = activeTab.remoteClient!;
    final serverParent = mount.virtualToRemoteServerPath(activeTab.currentPath);
    final tmp = await _cryptTmpDir();
    try {
      // Entries to overall progress: Article i of [i/n, (i+1)/n (consistent with local batch decryption)
      final n = localPaths.length;
      for (var i = 0; i < n; i++) {
        await _encryptUploadEntry(
          localPaths[i],
          client,
          mount,
          serverParent,
          tmp.path,
          onProgress == null ? null : (name, prog) => onProgress(name, (i + prog) / n),
          onFileProgress: onFileProgress,
        );
      }
      await loadDirectory(activeTab.currentPath, showLoading: false, clearCache: true);
    } finally {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  /// Encrypt upload to **Specify ** Remote Directory (not dependent on the current tab): select remote directory before local
  /// Clear encryption and upload. For safe "+-> remote-> encryption upload to remote."
  Future<void> encryptUploadToRemoteDir(
    List<String> localPaths,
    String connId,
    String serverPath, {
    String? profileId,
    BuildContext? context,
    void Function(String name, double progress)? onProgress,
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    RcloneCryptConfig? config = profileId != null
        ? (await CryptProfileService.instance.byId(profileId))?.toConfig()
        : null;
    config ??= await VaultCryptService.instance.getMasterConfig();
    if (config == null) return;
    NetworkConnectionModel? conn;
    for (final c in NetworkConnectionsService.getConnections()) {
      if (c.id == connId) {
        conn = c;
        break;
      }
    }
    if (conn == null) return;
    final mount = CryptMountPoint.remote(
      connId: connId,
      basePath: serverPath,
      config: config,
      profileId: profileId,
    );
    final client = NetworkConnectionsService.buildRemoteClient(conn);
    await client.connect();
    try {
      final tmp = await _cryptTmpDir();
      try {
        final serverParent = mount.virtualToRemoteServerPath('cryptremote://$connId|$serverPath');
        final n = localPaths.length;
        for (var i = 0; i < n; i++) {
          await _encryptUploadEntry(
            localPaths[i],
            client,
            mount,
            serverParent,
            tmp.path,
            onProgress == null ? null : (name, prog) => onProgress(name, (i + prog) / n),
            onFileProgress: onFileProgress,
          );
        }
      } finally {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      }
    } finally {
      try {
        await client.disconnect();
      } catch (_) {}
    }
  }

  /// Remote directory path integration (POSIX style, `/` that tolerates the need for parent trail tails).
  static String _joinRemotePath(String parent, String name) =>
      parent.endsWith('/') ? '$parent$name' : '$parent/$name';

  /// When local entries are written in a remote encrypted directory, which of the real names "service endname" is used.
  ///
  /// The disk name itself was downloaded from the original encrypt directory / before the file ** at this mount point configuration
  //, decipher the real name -- then harmonize `encryptXxxName(realName)`,
  /// Results are the same as original script** by integer** ([CryptOperations.isCipherFileName] has done round-trip
  /// Verify) ... so rename, rename and rename all the directories in ** real name space**
  /// Can't spell a ciphertext name with ` (1)`.
  String _plainNameForCryptUpload(
    String diskName,
    CryptMountPoint mount, {
    required bool isDirectory,
  }) {
    final isCipher = isDirectory
        ? CryptOperations.isCipherDirName(diskName, mount)
        : CryptOperations.isCipherFileName(diskName, mount);
    if (!isCipher) return diskName;
    final plain = _decryptNameSafe(mount, diskName, isDir: isDirectory);
    return (plain.isEmpty || plain == diskName) ? diskName : plain;
  }

  /// Encrypt local entries to flyers (direction).
  ///
  //** Encrypted direct (no secondary encryption)**: the source file itself is "readable directly by the current mount point"
  /// ciphertext " - content tape rclone magic header, and disk name can be decrypted back and forth as currently configured
  /// Direct upload bytes byte (not even provisional fallback). Typical source: encrypt the directory from the local location,
  /// or downloading encrypted files from a remote code directory. Decrypt (with other passwords)
  /// Will return to "encrypted post upload," which is no loss to any byte stream: it's still the original file of the user.
  ///
  /// [plainNameOverride] for rename conflict "Retain both / Rename" to final real name.
  /// [onFileProgress] is progress of the current file ** bytes** ( Already, Total): Encryption and uploads half,
  /// The denominator is "encrypted predefined text section x 2", which guarantees that the single tune will not fall back (for the inner progress bar of a double circle window).
  ///
  /// [encryptPlain] is plain (** pasted ** into remote encrypted directory), common specified entry
  /// **System upload, non-auto-encryption** (2026-10-24 user request): fully available in encrypted directory
  /// ciphertext coexists with a normal file, and the user should keep an ordinary...classic entry when copying a regular file.
  /// Direct semantics are not affected. The obvious "encrypted upload" menu takes the default value True, act unchanged.
  Future<void> _encryptUploadEntry(
    String localPath,
    RemoteClient client,
    CryptMountPoint mount,
    String serverParent,
    String tempDir,
    void Function(String name, double progress)? onProgress, {
    String? plainNameOverride,
    void Function(int bytes, int total)? onFileProgress,
    bool encryptPlain = true,
  }) async {
    final isDir = await Directory(localPath).exists();
    final base = p.basename(localPath);
    final detectedPlain = _plainNameForCryptUpload(base, mount, isDirectory: isDir);
    final hasOverride =
        plainNameOverride != null && plainNameOverride.trim().isNotEmpty;
    final plainName = hasOverride ? plainNameOverride.trim() : detectedPlain;
    // This entry is configured as a password by the current mount point (name level check-in).
    final entryIsCipher = isDir
        ? CryptOperations.isCipherDirName(base, mount)
        : CryptOperations.isCipherFileName(base, mount);

    if (isDir) {
      // Directory name: encryptDirName keeps a password in the encrypted directory (as-screw - round-trip)
      // (decrypt) Same as original bytes; normal directory for encryptPlain=false
      // Explicit name on the list.
      final encName = entryIsCipher || encryptPlain
          ? mount.crypt.encryptDirName(plainName)
          : plainName;
      final serverDir = _joinRemotePath(serverParent, encName);
      await client.createDirectory(serverDir);
      final entries = Directory(localPath).listSync();
      for (final e in entries) {
        await _encryptUploadEntry(
          e.path,
          client,
          mount,
          serverDir,
          tempDir,
          onProgress,
          onFileProgress: onFileProgress,
          encryptPlain: encryptPlain,
        );
      }
      onProgress?.call(plainName, 1.0);
      return;
    }

    final encName = mount.crypt.encryptFileName(plainName);
    final serverDest = _joinRemotePath(serverParent, encName);
    int plainSize = 0;
    try {
      plainSize = await File(localPath).length();
    } catch (_) {}

    // 1 Encrypted direct: content is authentic - > original file uploaded directly, no re-encryption.
    // - Here** does not require ** "The name has not been changed."
    // "The true name is encrypted" and the ciphertext is kept as it was. Old writing tape nameMatchesDisk guards,
    // The combination "Rename + ciphertext Source" will encrypt the message twice, and the user has access to the damaged file.
    if (entryIsCipher && await _isEncryptedPhysicalFile(localPath)) {
      debugPrint('[Z3nF113] Direct ciphertext upload (no double encryption): $base → $serverDest');
      await client.uploadFile(localPath, serverDest, (prog) {
        onProgress?.call(plainName, prog);
        if (plainSize > 0) {
          onFileProgress?.call((prog * plainSize).round(), plainSize * 2);
        }
      });
      if (plainSize > 0) onFileProgress?.call(plainSize * 2, plainSize * 2);
      return;
    }

    // 2-a plain and express text for pasting path: ** original upload** (specify + explicit text section), unencrypted.
    if (!encryptPlain) {
      final plainDest = _joinRemotePath(serverParent, plainName);
      debugPrint('[Z3nF113] Direct plaintext upload (no automatic encryption): $base → $plainDest');
      await client.uploadFile(localPath, plainDest, (prog) {
        onProgress?.call(plainName, prog);
        if (plainSize > 0) {
          onFileProgress?.call((prog * plainSize).round(), plainSize);
        }
      });
      if (plainSize > 0) onFileProgress?.call(plainSize, plainSize);
      return;
    }

    // 2-b General (obvious encryption upload): Encrypted to temporary file and uploaded (locally without disabilities).
    // Encrypt CryptOperations.encryptFileTo (stream, do not read entire files into memory),
    // Big files are much safer under readAsBytes + CryptFile.write.
    final tmp = File('$tempDir/$encName');
    final denom = plainSize > 0 ? plainSize * 2 : 0;
    await CryptOperations(mount).encryptFileTo(
      localPath,
      tmp.path,
      onFileProgress: denom > 0
          ? (bytes, _) => onFileProgress?.call(bytes, denom)
          : null,
    );
    if (denom > 0) onFileProgress?.call(plainSize, denom);
    await client.uploadFile(tmp.path, serverDest, (prog) {
      onProgress?.call(plainName, prog);
      if (denom > 0) {
        onFileProgress?.call(plainSize + (prog * plainSize).round(), denom);
      }
    });
    if (denom > 0) onFileProgress?.call(denom, denom);
    try {
      await tmp.delete();
    } catch (_) {}
  }

  /// Decrypt download: ** Save only local (no rewrite remote) after decrypting encrypted entries under the remote encrypted directory.
  ///
  /// Reservation to "just want a clear copy, don't touch the service end" scene; "decrypt" in the page menu
  /// Walking [decryptRemoteInPlace] (local copy + service end for in situ change of specifications).
  Future<void> decryptDownloadFromRemoteCrypt(
    List<String> virtualPaths, {
    BuildContext? context,
    String? destDir,
    void Function(String name, double progress)? onProgress,
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    await decryptRemoteInPlace(
      virtualPaths,
      context: context,
      destDir: destDir,
      replaceRemote: false,
      onProgress: onProgress,
      onFileProgress: onFileProgress,
    );
  }

  Future<void> _decryptDownloadEntry(
    String virtualPath,
    RemoteClient client,
    CryptMountPoint mount,
    String localParent,
    String localDest,
    void Function(String name, double progress)? onProgress, {
    /// Explicit ** byte progress of the current file (decrypted bytes, general bytes after decrypting).
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    final serverPath = mount.virtualToRemoteServerPath(virtualPath);
    final plainName = _decryptNameSafe(mount, serverPath, isDir: false);
    final isDir = await _remoteCryptIsDir(mount, virtualPath);
    if (isDir) {
      await Directory(localDest).create(recursive: true);
      final lister = RemoteCryptDirectoryLister(mount, client);
      final entries = await lister.listDirectory(virtualPath, showHidden: true, onlyEncrypted: false);
      for (final e in entries) {
        final childLocal = p.join(localDest, e.name);
        await _decryptDownloadEntry(
          e.physicalPath,
          client,
          mount,
          localDest,
          childLocal,
          onProgress,
          onFileProgress: onFileProgress,
        );
      }
      return;
    }
    final rc = await RemoteCryptFile.open(serverPath, mount.crypt, client);
    final decryptedSize = rc.length;
    final raf = await File(localDest).open(mode: FileMode.write);
    const chunk = 256 * 1024;
    var pos = 0;
    while (pos < decryptedSize) {
      final len = (pos + chunk < decryptedSize) ? chunk : decryptedSize - pos;
      final data = await rc.read(pos, len);
      if (data.isEmpty) break;
      await raf.writeFrom(data);
      pos += data.length;
      onProgress?.call(plainName, decryptedSize > 0 ? pos / decryptedSize : 1.0);
      onFileProgress?.call(pos, decryptedSize);
    }
    await raf.close();
    await rc.close();
  }

  // - --- Remote in situ encryption / decrypting (semantic alignment with local "in situ encrypt/ decipher") ----
  //
  // There is no local disk remote to rewrite directly, so it is:
  // ** Download -> Local Add/ Decrypt -> Backwrite Overwrite Location - > Delete Original**.
  //
  // Security agreement (must be maintained): ** Uploaded (rew) successfully before deleting the original**. Midway failure only
  // Leave the "new file + original" in the middle, there will never be an empty window on either side.

  /// Resolve the path of page view entries to a remote backend** real path**.
  ///
  /// Compatible in three forms: `remote://{connId}|{path}`, `cryptremote://{connId}|{path}`
  /// with the naked backend path (`FileItemModel.path` in normal remote tab is the back end path).
  static String _serverPathFromBrowserPath(String path) {
    var s = path;
    if (s.startsWith('remote://')) {
      s = s.substring('remote://'.length);
    } else if (s.startsWith('cryptremote://')) {
      s = s.substring('cryptremote://'.length);
    }
    final bar = s.indexOf('|');
    if (bar >= 0) s = s.substring(bar + 1);
    return s;
  }

  /// parsing/constructing the remote encryption mount point of the entry.
  ///
  /// - [rawPath] is `cryptremote://...` (in remote encryption tabs)-> to reuse registered mount points,
  /// Otherwise constructed immediately on a registration form (synthesis with the browser `loadDirectory`);
  /// - is a normal backend path (general remote directory)-> to construct temporary mount points for MIVEN with ** entry in the directory.
  /// That's "In situ Encryption and this directory becomes encryption root," which is consistent with the semantics of local in situ encryption.
  Future<CryptMountPoint?> _resolveRemoteMountForInPlace(
    String rawPath, {
    required String connId,
    required RcloneCryptConfig config,
    String? profileId,
  }) async {
    if (rawPath.startsWith('cryptremote://')) {
      final existing = CryptStreamServer.instance.findRemoteMount(rawPath);
      if (existing != null) return existing;
      return _buildRemoteMountForPath(rawPath);
    }
    final serverPath = _serverPathFromBrowserPath(rawPath);
    if (serverPath.isEmpty) return null;
    return CryptMountPoint.remote(
      connId: connId,
      basePath: p.posix.dirname(serverPath),
      config: config,
      profileId: profileId,
    );
  }

  /// LIST Remote Directory and Index "Name-> Entry" (for estimation/sizing).
  ///
  /// - Force real LIST (`forceRefresh: true`): In situ decrypting will change the service end entry immediately.
  /// The old type/old size in the page cache leads to the wrong branch of the process.
  Future<Map<String, RemoteFileItem>> _listRemoteIndex(
    RemoteClient client,
    String serverDir,
  ) async {
    try {
      final items = await client.listDirectory(serverDir, forceRefresh: true);
      return {for (final it in items) it.name: it};
    } catch (e) {
      debugPrint('[Z3nF113] LIST remote directory failed $serverDir: $e');
      return <String, RemoteFileItem>{};
    }
  }

  /// Search for entries by name in the remote directory index: first by original name and then by decrypted alias.
  ///
  /// cryptremote Virtual Path to **Expected **, while the real name of the service may be ciphertext (in situ encryption)
  /// over entries; just checking by the original name will skip upstream quietly and the user sees "no reaction."
  RemoteFileItem? _lookupRemoteEntry(
    Map<String, RemoteFileItem> index,
    String name,
    CryptMountPoint mount,
  ) {
    final direct = index[name];
    if (direct != null) return direct;
    for (final it in index.values) {
      try {
        final plain = it.isDirectory
            ? mount.crypt.decryptDirName(it.name)
            : mount.crypt.decryptFileName(it.name);
        if (plain.isNotEmpty && plain == name) return it;
      } catch (_) {}
    }
    return null;
  }

  /// Recursively delete remote entry (part protocol `delete(path, isDir)` only delete empty directory from bottom up here).
  Future<void> _deleteRemoteTree(
    RemoteClient client,
    String serverPath,
    bool isDir,
  ) async {
    if (!isDir) {
      await client.delete(serverPath, false);
      return;
    }
    List<RemoteFileItem> children;
    try {
      children = await client.listDirectory(serverPath, forceRefresh: true);
    } catch (_) {
      children = const [];
    }
    for (final child in children) {
      await _deleteRemoteTree(
        client,
        _joinRemotePath(serverPath, child.name),
        child.isDirectory,
      );
    }
    await client.delete(serverPath, true);
  }

  /// Upload the local specified directory tree to a remote directory (for back-writing phase decrypt).
  Future<void> _uploadPlainTree(
    Directory dir,
    RemoteClient client,
    String serverDir,
  ) async {
    await client.createDirectory(serverDir);
    for (final entity in dir.listSync()) {
      final name = p.basename(entity.path);
      final dest = _joinRemotePath(serverDir, name);
      if (entity is Directory) {
        await _uploadPlainTree(entity, client, dest);
      } else if (entity is File) {
        await client.uploadFile(entity.path, dest, (_) {});
      }
    }
  }

  /// Remote in situ encryption: encrypt and write back the same remote directory**.
  ///
  /// [paths] compatible `cryptremote://{connId}|{serverPath}` virtual path (in encrypted tabs)
  /// Combination of a specified entry) with the actual backend path in an ordinary remote directory.
  ///
  /// Single Entry Process: Download to Local Temporary Directory - > Configure Encryption by Mounted Point** Filename + Content**->
  /// Upload back to original parent directory - > Delete original text after success (direction of directory).
  ///
  /// - Encrypted back-service file name becomes a ciphertext file, and the normal remote list displays a string of obfuscated names; therefore here
  //** The directory is also registered as "associated remote encryption directory"** (similar to the local encrypted parent directory).
  /// Then browsing the directory will automatically switch to a client-end decryption view (specify name + horn).
  ///
  /// [onProgress] is an entry level** progress (0-1, converted to multiple total progress),
  /// [onFileProgress] is the **byte** progress for the current entry (download + upload two paragraphs combined).
  Future<void> encryptRemoteInPlace(
    List<String> paths, {
    BuildContext? context,
    void Function(String name, double progress)? onProgress,
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    if (paths.isEmpty) return;
    final conn = activeTab.remoteConnection;
    final client = activeTab.remoteClient;
    if (conn == null || client == null) throw StateError('Remote connection unavailable');
    final config = await VaultCryptService.instance.getMasterConfig();
    if (config == null) throw StateError('Encryption master password not configured');
    final activeProfile = await CryptProfileService.instance.activeProfile();

    final total = paths.length;
    final tmpDir = await _cryptTmpDir();
    // Directory to be registered as associated remote encryption directory.
    // If the directory (including subdirectories) that is covered by the registration form does not repeat the registration - encrypt another entry inside the encrypted directory,
    // The parent directory is already a confidential subdirectorate, and treating it as the new MIVEN will mess up the entire encrypted view.
    final registeredDirs = <String>{};
    // Process failed entries (service end could not find / mount point parsing) to give visible feedback after completion,
    // To avoid "encryption but nothing happened."
    final skipped = <String>[];
    var processed = 0;
    List<RemoteCryptDirRecord> knownRemoteDirs = const [];
    try {
      knownRemoteDirs = await CryptMountService.loadRemoteEncryptedDirs();
    } catch (_) {}
    try {
      for (var i = 0; i < total; i++) {
        if (_isOperationCancelled) throw Exception('Cancelled');
        final raw = paths[i];
        final serverPath = _serverPathFromBrowserPath(raw);
        if (serverPath.isEmpty) continue;
        final parentServer = p.posix.dirname(serverPath);
        final baseName = p.posix.basename(serverPath);
        final mount = await _resolveRemoteMountForInPlace(
          raw,
          connId: conn.id,
          config: config,
          profileId: activeProfile?.id,
        );
        if (mount == null) {
          skipped.add(baseName);
          continue;
        }

        final index = await _listRemoteIndex(client, parentServer);
        // Hits may come from two path patterns:
        // - Normal remote directory - >baseName is the service's real name, direct hit;
        // - cryptremote Virtual Path - > baseName is ** Expressed name **, and the real name of the service may be encrypted
        // (in situ encrypted entry) - > Need to match aliases by "decrypted name".
        // The old implementation was only checked by the original name, after miss ** silently returned** and then "decrypted" again.
        // Encryption doesn't look like anything.
        final info = _lookupRemoteEntry(index, baseName, mount);
        if (info == null) {
          skipped.add(baseName);
          continue; // This entry is no longer available on the server (deleted externally / name does not match)
        }
        // All downloads/deletes using the **real serviceend path from LIST ** instead of directing the virtual explicit path
        // When the serviceend path is used (a ciphertext entry will point to a non-existent name).
        final realServerPath = info.path.isNotEmpty
            ? info.path
            : _joinRemotePath(parentServer, info.name);
        final realBaseName = p.posix.basename(realServerPath);
        final isDir = info.isDirectory;
        final itemBytes = isDir ? 0 : info.size.clamp(0, 1 << 62);

        // Progress: Entry i of [i, i+1], entry "download" for the first half and "encrypted upload" for second half.
        void emitOverall(double fileFrac) =>
            onProgress?.call(realBaseName, ((i + fileFrac.clamp(0.0, 1.0)) / total));
        // Byte progress: download d - [0, size] + upload u - [0, size], denominator 2*size, guarantee that the single call will not return.
        void emitBytes(int downloaded, int uploaded) {
          if (itemBytes <= 0) {
            onFileProgress?.call(0, 0);
            return;
          }
          onFileProgress?.call(downloaded + uploaded, itemBytes * 2);
        }

        emitOverall(0);
        emitBytes(0, 0);

        final localTmp = p.join(tmpDir.path, realBaseName);
        if (isDir) {
          await _downloadRemoteDirectory(client, realServerPath, localTmp);
          emitOverall(0.5);
        } else {
          await client.downloadFile(realServerPath, localTmp, (prog) {
            emitOverall(0.5 * prog);
            emitBytes((prog * itemBytes).round(), 0);
          });
          emitOverall(0.5);
          emitBytes(itemBytes, 0);
        }

        // Encrypt file name + content uploads back to original parent directory (reuse exactly the same entry as "encrypted upload")
        await _encryptUploadEntry(
          localTmp,
          client,
          mount,
          parentServer,
          tmpDir.path,
          (name, prog) {
            emitOverall(0.5 + 0.5 * prog);
            if (itemBytes > 0) emitBytes(itemBytes, (prog * itemBytes).round());
          },
          // The encryption phase itself is a byte (large file encryption is a pure CPU time period, without which the inner progress bar will be stuck)
          onFileProgress: (bytes, tot) {
            if (itemBytes <= 0 || tot <= 0) return;
            emitBytes(itemBytes, ((bytes / tot) * itemBytes).round());
          },
        );

        // Delete original only after uploading successfully
        await _deleteRemoteTree(client, realServerPath, isDir);
        processed++;
        try {
          if (isDir && Directory(localTmp).existsSync()) {
            Directory(localTmp).deleteSync(recursive: true);
          } else if (File(localTmp).existsSync()) {
            File(localTmp).deleteSync();
          }
        } catch (_) {}

        emitOverall(1.0);
        emitBytes(itemBytes, itemBytes);

        // "In situ Encryption, this directory is Mvgen": The browsing layer automatically cuts to the client decryption view after registration
        // (specify name + punctuation) otherwise the user can only see a string of code ciphertext symbols.
        final alreadyCovered = knownRemoteDirs.any(
          (r) =>
              r.connId == conn.id &&
              (parentServer == r.serverPath ||
                  parentServer.startsWith('${r.serverPath}/')),
        );
        if (!alreadyCovered) registeredDirs.add(parentServer);
      }
      if (skipped.isNotEmpty) {
        debugPrint('[Z3nF113] encryptRemoteInPlace skipped ${skipped.length} entries: '
            '${skipped.join(', ')}');
      }
      // If you don't get it done, you give me a visual error, not "nothing happens."
      if (processed == 0 && skipped.isNotEmpty && !_isOperationCancelled) {
        throw StateError('No remote entries eligible for in-place encryption: ${skipped.join(', ')}');
      }
      for (final dir in registeredDirs) {
        await CryptMountService.addRemoteEncryptedDir(
          conn.id,
          dir,
          profileId: activeProfile?.id,
          name: p.posix.basename(dir),
        );
      }
      await refreshCryptMountPoints();
      await loadDirectory(activeTab.currentPath, showLoading: false, clearCache: true);
    } finally {
      try {
        tmpDir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  /// Remote in situ decrypt: ** saved to local** after decryption of the remote password entry and returned to the remote original directory
  /// Replace the original ciphertext (rew and delete the original code after success, directory return).
  ///
  /// Compared to the old decryption download only to local, user claims are "decrypt = really encrypt this file from
  /// Status removed ": Leave an explicit copy locally and replace it in the original directory of the service.
  ///
  /// [virtualPaths] is a `cryptremote://{connId}|{serverEncryptedPath}` virtual path.
  /// [destDir] is a local specified copy directory, default `/storage/emulated/0/Z3nF113/RemoteDecrypted`.
  /// [replaceRemote] replaces the service end password with an explicit rewrite when it is true (default); for false
  /// Only local copies.
  Future<void> decryptRemoteInPlace(
    List<String> virtualPaths, {
    BuildContext? context,
    String? destDir,
    bool replaceRemote = true,
    void Function(String name, double progress)? onProgress,
    void Function(int bytes, int total)? onFileProgress,
  }) async {
    if (virtualPaths.isEmpty) return;
    if (!await _ensureVaultSession(context)) return;
    final client = activeTab.remoteClient;
    if (client == null) throw StateError('Remote connection unavailable');
    final target = destDir ?? _remoteDecryptDefaultTarget(replaceRemote);
    await Directory(target).create(recursive: true);
    // When default drop directory (unclearly specified [destDir]) and "decrypt + rewrite replacement", the local specification is only
    // ** Transit** -- the whole operation has to be cleaned up automatically, otherwise `RemoteDecrypted` will accumulate more and more.
    // (User feedback: provisional files of the directory have not been cleaned after remote decrypting)
    // Pure download (replaceRemote=false)
    // It's the end product and it doesn't clean up.
    final bool cleanupStaging = destDir == null && replaceRemote;

    final total = virtualPaths.length;
    final touchedDirs = <String, CryptMountPoint>{};
    try {
      for (var i = 0; i < total; i++) {
        if (_isOperationCancelled) throw Exception('Cancelled');
        final virtualPath = virtualPaths[i];
        var mount = CryptStreamServer.instance.findRemoteMount(virtualPath);
        mount ??= await _buildRemoteMountForPath(virtualPath);
        if (mount == null) continue;
        final serverPath = mount.virtualToRemoteServerPath(virtualPath);
        final parentServer = p.posix.dirname(serverPath);
        final index = await _listRemoteIndex(client, parentServer);
        final info = index[p.posix.basename(serverPath)];
        final isDir = info?.isDirectory ?? false;
        final plainName = _decryptNameSafe(mount, serverPath, isDir: isDir);
        final itemBytes =
            (!isDir && info != null) ? info.size.clamp(0, 1 << 62) : 0;

        // Decrypt + Rewrite is one half of the entry in two paragraphs; the entire section is decrypted at download only.
        final firstSpan = replaceRemote ? 0.5 : 1.0;
        void emitOverall(double fileFrac) =>
            onProgress?.call(plainName, ((i + fileFrac.clamp(0.0, 1.0)) / total));

        emitOverall(0);
        onFileProgress?.call(0, 0);

        final localDest = p.join(target, plainName);
        if (isDir) await Directory(localDest).create(recursive: true);

        // 1 Decrypt to local (directional regression). Byte progress is converted by "decrypt + rewrite".
        // Size x2 after decrypting, make sure the inner progress bar does not fall back.
        final byteDenom = itemBytes > 0 ? itemBytes * 2 : 0;
          await _decryptDownloadEntry(
            virtualPath,
            client,
            mount,
            target,
            localDest,
            (name, prog) => emitOverall(firstSpan * prog),
            // Decrypt byte map of 0.size to the first half of "two denominators"
            onFileProgress: byteDenom > 0
                ? (bytes, _) => onFileProgress?.call(bytes, byteDenom)
                : onFileProgress,
          );
          emitOverall(firstSpan);

        if (replaceRemote) {
          // 2 Explicit callback to remote original directory (same name replacement)
          final remoteDir = _joinRemotePath(parentServer, plainName);
          if (isDir) {
            await _uploadPlainTree(Directory(localDest), client, remoteDir);
          } else {
            final size = await File(localDest).length();
            await client.uploadFile(localDest, remoteDir, (prog) {
              emitOverall(firstSpan + (1 - firstSpan) * prog);
              if (size > 0) {
                onFileProgress?.call(size + (prog * size).round(), size * 2);
              }
            });
          }
          // 3 Delete the original ciphertext only after writing back successfully
          await _deleteRemoteTree(client, serverPath, isDir);
        }

        emitOverall(1.0);
        if (byteDenom > 0) onFileProgress?.call(byteDenom, byteDenom);
        touchedDirs[parentServer] = mount;
      }

      // In the directory there are no passwords - > Cancel "Relationship Remote Encryption Directory" registration (as local decrypt).
      // Keep a register while it's still there, otherwise the other ciphertext in the directory will change their names.
      if (replaceRemote) {
        await _dropRemoteCryptDirIfEmpty(client, touchedDirs);
      }
      await refreshCryptMountPoints();
      await loadDirectory(activeTab.currentPath, showLoading: false, clearCache: true);
    } finally {
      if (cleanupStaging) {
        try {
          final dir = Directory(target);
          if (dir.existsSync()) dir.deleteSync(recursive: true);
          // If empty, remove the RemoteDecrypted directory and avoid leaving an empty shell directory.
          final parent = Directory(p.dirname(target));
          if (parent.existsSync()) {
            try {
              if (parent.listSync().isEmpty) parent.deleteSync(recursive: true);
            } catch (_) {}
          }
        } catch (_) {}
      }
    }
  }

  /// Write off remote encrypted directory registration (as determined by root table** of the registration form) when there is no password in the directory.
  Future<void> _dropRemoteCryptDirIfEmpty(
    RemoteClient client,
    Map<String, CryptMountPoint> touchedDirs,
  ) async {
    if (touchedDirs.isEmpty) return;
    try {
      final records = await CryptMountService.loadRemoteEncryptedDirs();
      for (final r in records) {
        final hit = touchedDirs.entries.any(
          (e) =>
              e.value.remoteConnId == r.connId &&
              (e.key == r.serverPath || e.key.startsWith('${r.serverPath}/')),
        );
        if (!hit) continue;
        // ** Register its own ** password/salt for residual determination (this directory may be tied to a non-default file)
        final virtualRoot = 'cryptremote://${r.connId}|${r.serverPath}';
        var mount = CryptStreamServer.instance.findRemoteMount(virtualRoot);
        mount ??= await _buildRemoteMountForPath(virtualRoot);
        if (mount == null) continue;
        if (await _remoteDirHasCiphertext(client, mount, r.serverPath)) continue;
        await CryptMountService.removeRemoteEncryptedDir(r.connId, r.serverPath);
      }
    } catch (e) {
      debugPrint('[Z3nF113] Failed to unregister remote encryption directory: $e');
    }
  }

  /// Whether there still exists a password entry in the remote directory** capable of decrypting to [mount]**.
  Future<bool> _remoteDirHasCiphertext(
    RemoteClient client,
    CryptMountPoint mount,
    String serverDir,
  ) async {
    try {
      final items = await client.listDirectory(serverDir, forceRefresh: true);
      for (final it in items) {
        final isCipher = it.isDirectory
            ? CryptOperations.isCipherDirName(it.name, mount)
            : CryptOperations.isCipherFileName(it.name, mount);
        if (isCipher) return true;
      }
    } catch (e) {
      debugPrint('[Z3nF113] Failed to check for remote ciphertext remnants $serverDir: $e');
      return true; // If you can't find it, we'd rather keep a register.
    }
    return false;
  }

  /// Remote encryption internal copy/move: copy or move source code entry to target remote encryption directory.
  ///
  /// Mobile server rename (zero traffic) within the same mount point; copying is downloaded in original text and sent above
  /// (Content is authentic, filenames are encrypted by password) . Directory recursively processed.
  Future<void> cryptRemoteCopyOrMove(
    List<String> sourceVirtualPaths,
    String destVirtualParent, {
    required bool isCut,
    BuildContext? context,
    /// Corresponding to the [sourceVirtualPaths] "is a directory" mark.
    /// Cross directory Paste Source is no longer in currentFiles and must be used to determine the directory.
    /// Otherwise the directory will be misconstrued as a file (only an empty file is copied).
    List<bool>? sourceIsDir,
    void Function(String name, double progress)? onProgress,
  }) async {
    if (!activeTab.isCryptRemote || activeTab.remoteClient == null) return;
    // Copying/movement within the encryption area is a purely encrypted operation (the content does not appear explicitly) and no talking gates are required.
    final mount = CryptStreamServer.instance.findRemoteMount(destVirtualParent) ??
        await _buildRemoteMountForPath(destVirtualParent);
    if (mount == null) return;
    final client = activeTab.remoteClient!;
    final destServerParent = mount.virtualToRemoteServerPath(destVirtualParent);
    for (var i = 0; i < sourceVirtualPaths.length; i++) {
      final srcVirtual = sourceVirtualPaths[i];
      final serverOld = mount.virtualToRemoteServerPath(srcVirtual);
      final srcFile = currentFiles.where((f) => f.path == srcVirtual).firstOrNull;
      final isDir = (sourceIsDir != null && i < sourceIsDir.length)
          ? sourceIsDir[i]
          : (srcFile?.isDirectory ?? false);
      // ** Normal entry in mixed directory co-existed with ciphertext**: name reverberation failed.
      // The old writing is unconditional and the encryptFileName (specify) will give it a ciphertext name.
      // Turns out, "The name exculpates, but the content is explicit."
      // "Only encrypt files, not auto-encrypted ordinary files")
      final serverBase = p.basename(serverOld);
      final srcIsCipher = isDir
          ? CryptOperations.isCipherDirName(serverBase, mount)
          : CryptOperations.isCipherFileName(serverBase, mount);
      final String destName;
      if (srcIsCipher) {
        final plainBase = _decryptNameSafe(mount, serverOld, isDir: isDir);
        destName = isDir
            ? mount.crypt.encryptDirName(plainBase)
            : mount.crypt.encryptFileName(plainBase);
      } else {
        destName = serverBase;
      }
      final destServer = destServerParent.endsWith('/')
          ? '$destServerParent$destName'
          : '$destServerParent/$destName';
      if (isCut) {
        await client.rename(serverOld, destServer);
      } else {
        await _cryptRemoteCopyEntry(serverOld, destServer, isDir, client, mount, onProgress);
      }
      onProgress?.call(
        srcIsCipher
            ? _decryptNameSafe(mount, serverOld, isDir: isDir)
            : serverBase,
        1.0,
      );
    }
    await loadDirectory(activeTab.currentPath, showLoading: false, clearCache: true);
  }

  Future<void> _cryptRemoteCopyEntry(
    String serverOld,
    String destServer,
    bool isDir,
    RemoteClient client,
    CryptMountPoint mount,
    void Function(String name, double progress)? onProgress,
  ) async {
    if (isDir) {
      await client.createDirectory(destServer);
      // Lists the source directory sub-items (on temporary mount) and reproduces them one by one.
      final tmpMount = CryptMountPoint.remote(
        connId: mount.remoteConnId!,
        basePath: mount.remoteBasePath!,
        config: mount.config,
        profileId: mount.remoteProfileId,
        name: mount.name,
      );
      // Construct a temporary client enumerator using the virtual path of the source directory
      final virtualDir = 'cryptremote://${mount.remoteConnId}|$serverOld';
      final lister = RemoteCryptDirectoryLister(tmpMount, client);
      final entries = await lister.listDirectory(virtualDir, showHidden: true, onlyEncrypted: false);
      for (final e in entries) {
        final childServerOld = mount.virtualToRemoteServerPath(e.physicalPath);
        final childIsDir = e.isDirectory;
        // Normal entry in the mixed directory ([RemoteCryptDirectoryLister] has been rounded by name)
        // Check, isEncrypted=false) Keep the name as it is and don't have a ciphertext address.
        final childDestName = e.isEncrypted
            ? (childIsDir
                ? mount.crypt.encryptDirName(e.name)
                : mount.crypt.encryptFileName(e.name))
            : e.name;
        final childDest = destServer.endsWith('/')
            ? '$destServer$childDestName'
            : '$destServer/$childDestName';
        await _cryptRemoteCopyEntry(childServerOld, childDest, childIsDir, client, mount, onProgress);
      }
      return;
    }
    final tmp = File('${(await _cryptTmpDir()).path}/${p.basename(destServer)}');
    await client.downloadFile(serverOld, tmp.path, (_) {});
    await client.uploadFile(tmp.path, destServer, (_) {});
    try {
      await tmp.delete();
    } catch (_) {}
  }

  /// Safe Decrypt Name (failure to return original name)
  String _decryptNameSafe(CryptMountPoint mount, String serverPath, {required bool isDir}) {
    try {
      final base = p.basename(serverPath);
      return isDir ? mount.crypt.decryptDirName(base) : mount.crypt.decryptFileName(base);
    } catch (_) {
      return p.basename(serverPath);
    }
  }

  /// Determines whether the remote encryption virtual path is a directory (combined with current list and mount point information)
  Future<bool> _remoteCryptIsDir(CryptMountPoint mount, String virtualPath) async {
    final item = currentFiles.where((f) => f.path == virtualPath).firstOrNull;
    if (item != null) return item.isDirectory;
    return false;
  }

  /// Decrypt the true filename of the encrypted file; returns null when the file is not an encrypted mount point or unencrypted
  Future<String?> _realNameOfEncryptedFile(String path) async {
    try {
      await _ensureCryptMountsLoaded();
      var mount = _findCryptMountForPath(path);
      // Consistent with _decryptCryptFileIfNeeded: Virtual path cannot be determined using magic, but it is not possible to use a mogic.
      // Start by detecting temporary mounts by directory (covering the scene of "in situ encryption in a root directory")
      mount ??= await _ephemeralMountForDir(p.dirname(path));
      // The parent directory itself may also be an encrypted directory (ciphertext on disk)-> sequentially traced
      mount ??= await _ancestorCryptMountFor(path);
      if (mount == null && await _isEncryptedPhysicalFile(path)) {
        mount = await _buildMasterMountFor(p.dirname(path));
      }
      if (mount == null) return null;
      final physicalPath = await mount.resolvePhysicalPath(path);
      if (!await _isEncryptedPhysicalFile(physicalPath)) return null;
      return mount.crypt.decryptFileName(p.basename(physicalPath));
    } catch (_) {
      return null;
    }
  }

  List<FolderTab> get tabs => _tabs;
  int get activeTabIndex => _activeTabIndex;

  FolderTab get activeTab {
    if (_tabs.isEmpty) {
      _tabs = [FolderTab(id: 'default', currentPath: _rootPath.isNotEmpty ? _rootPath : '/')];
    }
    return _tabs[_activeTabIndex];
  }

  void addTab(String path) {
    final newTab = FolderTab(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      currentPath: path,
    );
    if (isSplitMultiTabActive) {
      // Dual-window multiple tabs: add tabs to the unfocused **pane display.
      // The activated tab maintains its window position unchanged and is replaced by the inactive side of the window.
      _tabs.add(newTab);
      _placeTabInInactivePane(_tabs.length - 1);
    } else if (enableSplitScreen && _tabs.length >= 2) {
      // Dual-window does not enable multiple tabs: maintain the behaviour and replace inactive tab
      final inactiveIndex = _activeTabIndex == 0 ? 1 : 0;
      _tabs[inactiveIndex] = newTab;
      _activeTabIndex = inactiveIndex;
    } else {
      _tabs.add(newTab);
      _activeTabIndex = _tabs.length - 1;
    }
    _persistTabs();
    notifyListeners();
    loadDirectory(path);
  }

  /// Open a remote connection in a new (or existing) tab, reusing the
  /// DirectoryScreen UI instead of the old RemoteExplorerScreen.
  Future<void> openRemoteTab(RemoteClient client, NetworkConnectionModel connection) async {
    final newTab = FolderTab(
      id: 'remote_${connection.name}_${DateTime.now().millisecondsSinceEpoch}',
      currentPath: connection.rootPath,
      isRemote: true,
      remoteClient: client,
      remoteConnection: connection,
    );

    if (isSplitMultiTabActive) {
      // Dual-window multi-labelling: each remote connection independently becomes a tab, with an additional pane unfocused**,
      // Do not overwrite open remote connections; tabs are activated to keep the window position unchanged.
      _tabs.add(newTab);
      _placeTabInInactivePane(_tabs.length - 1);
    } else if (enableSplitScreen) {
      // Dual-window does not enable multiple tabs: maintain the behaviour - remove all already remote tabs and replace inactive tabs.
      // There are only two panes in the dual-window, and remote connections always take one of them. Coverage is expected behavior.
      _tabs.removeWhere((t) => t.isRemote);
      if (_tabs.length >= 2) {
        final inactiveIndex = _activeTabIndex == 0 ? 1 : 0;
        _tabs[inactiveIndex] = newTab;
        _activeTabIndex = inactiveIndex;
      } else {
        _tabs.add(newTab);
        _activeTabIndex = _tabs.length - 1;
      }
    } else {
      // Single window mode: each remote client creates a new stand-alone tab and no longer removes open remote tabs,
      // Avoids the remote connection to be opened and overwrites the first remote connection.
      _tabs.add(newTab);
      _activeTabIndex = _tabs.length - 1;
    }
    _persistTabs();
    notifyListeners();

    // For SMB with generic root path, keep "/" to list all shared directories.
    await loadDirectory(newTab.currentPath);
  }

  /// Returns true if [type] represents an SMB/LAN connection.
  ///
  /// Matches by substring because type values may be localized or use legacy
  /// names such as `Samba` or `CIFS`.
  static bool isSmbType(String type) {
    // Unified walk contains matches (including historical Samba/CIFS), see NetworkConnectionsService.
    return NetworkConnectionsService.isSmbType(type);
  }

  static const Set<String> _ignoredSmbShareNames = {
    'ipc\$',
    'print\$',
    'admin\$',
    'c\$',
    'd\$',
    'e\$',
    'f\$',
  };

  static const List<String> _defaultSmbShareNames = [
    'Public', 'Shared', 'share', 'Shares', 'files', 'Files', 'data', 'Data',
    'Documents', 'Docs', 'Home', 'home', 'homes', 'Media', 'media', 'NAS', 'nas',
    'Videos', 'Movies', 'Music', 'Download', 'Downloads', 'backup', 'Backup',
    'Multimedia', 'video', 'photo', 'music', 'Recordings', 'storage', 'Storage',
    'archive', 'Archive', 'workspace', 'Workspace', 'sync', 'Sync',
    'Software', 'Games', 'work', 'server', 'fileshare',
    'project', 'projects', 'tmp', 'Temp', 'temp',
    'share1', 'share2', 'data1', 'data2', 'files1', 'files2',
    'Photos', 'Pictures', 'Images', 'TV', 'Movie',
    'Anime', 'anime', 'Cartoons', 'cartoons',
    'Documentaries', 'documentaries', 'Sports', 'sports',
    'Users', 'users', 'Profile',
    'disk', 'Disk', 'cloud', 'Cloud',
    'Volume1', 'volume1', 'Volume', 'volume',
    'Volume2', 'volume2', 'Volume3', 'volume3',
    'everyone', 'guest', 'nobody', 'root',
    'usb', 'USB', 'usb1', 'USB1',
    'external', 'External', 'external1', 'External1',
    'backups', 'film', 'films', 'audio', 'picture', 'image',
    'Web', 'TimeMachineBackup', 'SmartWare',
    'terramaster', 'TerraMaster', 'asustor', 'Asustor',
    'buffalo', 'Buffalo',
    'gongxiang', 'gonggong', 'xiazai', 'yingyin',
    'yinyue', 'tupian', 'wenjian', 'ziyuan',
    'shuju', 'beifen', 'yingshi', 'boke',
    'ruanjian', 'yingpan', 'cangku',
    'jiankang', 'shexiang', 'shebei', 'shequ',
    'bangong', 'bangongwenjian', 'xuexi', 'xuexiziliao',
    'youxi', 'youxianzhuang', 'xiaoshuo', 'xiaoshuowenjian',
    'admin', 'Admin', 'administrator', 'Administrator',
    'Sharing', 'sharing',
  ];

  static String? _pickBrowsableSmbSharePath(List<RemoteFileItem> items) {
    for (final item in items) {
      if (!item.isDirectory) continue;
      final lowerName = item.name.toLowerCase();
      if (_ignoredSmbShareNames.contains(lowerName)) continue;
      if (lowerName.endsWith(r'$')) continue;
      return '/${item.name}';
    }
    return null;
  }

  static Iterable<String> _tokenizeSmbGuessSource(String raw) sync* {
    for (final part in raw.split(RegExp(r'[\\/\s._-]+'))) {
      final token = part.trim();
      if (token.length >= 2) {
        yield token;
      }
    }
  }

  static List<String> _buildSmbShareGuessNames(NetworkConnectionModel? connection) {
    final ordered = <String>[];
    final seen = <String>{};

    void addCandidate(String? value) {
      final candidate = value?.trim();
      if (candidate == null || candidate.isEmpty) return;
      final normalized = candidate.replaceAll('\\', '/').trim();
      if (normalized.isEmpty || normalized == '/') return;
      if (normalized.contains('/')) {
        final firstSegment = normalized
            .split('/')
            .firstWhere((segment) => segment.isNotEmpty, orElse: () => '');
        addCandidate(firstSegment);
        return;
      }
      final lower = normalized.toLowerCase();
      if (_ignoredSmbShareNames.contains(lower)) return;
      if (seen.add(lower)) {
        ordered.add(normalized);
      }
    }

    for (final name in _defaultSmbShareNames) {
      addCandidate(name);
    }

    if (connection != null) {
      addCandidate(connection.rootPath);
      addCandidate(connection.username);

      final host = connection.host.trim();
      if (host.isNotEmpty) {
        addCandidate(host);
        addCandidate(host.split(':').first);
        addCandidate(host.split('.').first);
        for (final token in _tokenizeSmbGuessSource(host)) {
          addCandidate(token);
        }
      }

      final connectionName = connection.name.trim();
      if (connectionName.isNotEmpty) {
        addCandidate(connectionName);
        for (final token in _tokenizeSmbGuessSource(connectionName)) {
          addCandidate(token);
        }
      }
    }

    return ordered;
  }

  static Future<String?> detectSmbShare(RemoteClient client, {NetworkConnectionModel? connection, bool forceRefresh = false}) async {
    try {
      final rootItems = await client.listDirectory('/', forceRefresh: forceRefresh);
      final detectedFromRoot = _pickBrowsableSmbSharePath(rootItems);
      if (detectedFromRoot != null) {
        return detectedFromRoot;
      }
    } catch (e) {
      debugPrint('SMB root share list failed: $e');
    }

    for (final guess in _buildSmbShareGuessNames(connection)) {
      try {
        await client.listDirectory('/$guess');
        return '/$guess';
      } catch (_) {
        // continue to next guess
      }
    }

    return null;
  }

  /// List the path to a shared name (e. g. `/Public`) that can be viewed on a SMB server.
  /// Reuse [_ignoredSmbShareNames] and `$` ending filter, consistent with [detectSmbShare].
  /// Call for SMB to add the wizard "Scan shared name" button: list root directory sharing after connection for user-point selection.
  static Future<List<String>> listSmbShares(RemoteClient client) async {
    final items = await client.listDirectory('/');
    final shares = <String>[];
    for (final item in items) {
      if (!item.isDirectory) continue;
      final lower = item.name.toLowerCase();
      if (_ignoredSmbShareNames.contains(lower)) continue;
      if (lower.endsWith(r'$')) continue;
      shares.add('/${item.name}');
    }
    return shares;
  }

  /// Scan SMB sharing devices in the local area network (no prefilling of IP addresses).
  /// [LanClient.scanSubnet] first detects equipment to open 445 ports (including NetBIOS hostname)
  //, and try to list root shared names (reply [listSmbShares]'s filter logic) one by one.
  /// Returns the list of devices; shares that can be found but cannot be listed (if authentication is required) are empty lists.
  static Future<List<SmbDiscoveredDevice>> discoverSmbDevices({
    String username = '',
    String password = '',
    Function(double)? onProgress,
  }) async {
    final discovered = await LanClient.scanSubnet(
      onProgress: onProgress ?? (double _) {},
      // SMB Wizard only cares 445: Clean 5 ports to keep each host white ~1.2s
      ports: const {445: 'SMB'},
    );
    final smbDevices = discovered.where((d) => d.type == 'SMB').toList();
    // Multiple devices for parallel detection of shared names: the old version follows one stage at a time, with four of the worst sets of evidence x 6s overtime.
    // More than one total equipment waits for linear accumulation. Each unit continues to follow the sequence of candidate chains. (The order makes sense:
    // Users prioritize and avoid multiple authentication of the same server)
    final result = await Future.wait(smbDevices.map((d) async {
      // The selection order is consistent with the official connection (see kSmbAnonymousUsernames): completed by user
      // File (user name is empty or standard anonymous) and then fallback the rest of the anonymous identity -- different solids
      // Samba The anonymous cache name is different, only try guest will not be shared on part of the OpenWrt solid.
      final attempts = <List<String>>[
        <String>[username, password],
        for (final candidate in kSmbAnonymousUsernames)
          if (candidate != username) <String>[candidate, ''],
      ];
      List<String>? shares;
      Object? lastErr;
      for (final cred in attempts) {
        final client = LanClient(
          host: d.host,
          port: d.port,
          username: cred[0],
          password: cred[1],
        );
        try {
          await client.connect().timeout(const Duration(seconds: 6));
          final list = await listSmbShares(client);
          shares = list.map((s) => s.startsWith('/') ? s.substring(1) : s).toList();
          break;
        } catch (e) {
          lastErr = e;
        } finally {
          try {
            await client.disconnect();
          } catch (_) {
            // Ignore disconnection anomaly
          }
        }
      }
      if (shares == null && lastErr != null && username.isEmpty) {
        debugPrint('[Z3nF113] discoverSmbDevices: ${d.host} share list failed: $lastErr');
      }
      // Show the host as long as the 445 port is open, whether or not the share can be listed (not timed empty list)
      return SmbDiscoveredDevice(
        host: d.host,
        hostName: d.hostName,
        shares: shares ?? const <String>[],
      );
    }));
    // Placing a hostname in front, the rest is sorted by last IP and the list is more stable and readable
    result.sort((a, b) {
      if (a.hasHostName != b.hasHostName) return a.hasHostName ? -1 : 1;
      final ai = int.tryParse(a.host.split('.').last) ?? 0;
      final bi = int.tryParse(b.host.split('.').last) ?? 0;
      return ai.compareTo(bi);
    });
    return result;
  }

  /// Factory: create the correct RemoteClient subclass for a connection model.
  ///
  /// Fulfilling commission to [NetworkConnectionsService.buildRemoteClient]: Two have been duplicated.
  /// Type determination (type may be localized tag) will split up a single leak.
  static RemoteClient createRemoteClient(NetworkConnectionModel conn) {
    return NetworkConnectionsService.buildRemoteClient(conn);
  }

  /// Download `remote://{connectionId}|{remotePath}` files to local cache and return to local path.
  /// for local File scene calls such as image viewers (remote images cannot be read directly by File().
  /// Cached returns directly. Failed to return null.
  static Future<String?> downloadRemoteFileToCache(String remotePathStr) async {
    try {
      if (!remotePathStr.startsWith('remote://')) return null;
      final uriPart = remotePathStr.substring('remote://'.length);
      final sep = uriPart.indexOf('|');
      if (sep < 0) return null;
      final connectionId = uriPart.substring(0, sep);
      final remotePath = uriPart.substring(sep + 1);
      final conn = NetworkConnectionsService.getConnections()
          .where((c) => c.id == connectionId)
          .firstOrNull;
      if (conn == null) return null;
      final client = createRemoteClient(conn);
      await client.connect();
      try {
        final cacheDir = Directory('/storage/emulated/0/Z3nF113/.remote_cache');
        if (!cacheDir.existsSync()) cacheDir.createSync(recursive: true);
        final baseName = p.basename(remotePath);
        final cacheName = '${remotePathStr.hashCode}_$baseName';
        final cachePath = p.join(cacheDir.path, cacheName);
        if (!File(cachePath).existsSync()) {
          await client.downloadFile(remotePath, cachePath, (_) {});
        }
        return cachePath;
      } finally {
        await client.disconnect();
      }
    } catch (e) {
      debugPrint('[Z3nF113] downloadRemoteFileToCache error: $e');
      return null;
    }
  }

  /// Parsing `remote://{connId}|{serverPath}`, returns (connectionId, serverPath) or null.
  static List<String>? parseRemotePathParts(String remotePathStr) {
    if (!remotePathStr.startsWith('remote://')) return null;
    final uriPart = remotePathStr.substring('remote://'.length);
    final sep = uriPart.indexOf('|');
    if (sep < 0) return null;
    return [uriPart.substring(0, sep), uriPart.substring(sep + 1)];
  }

  //_Other Organiser
  static NetworkConnectionModel? connectionForRemotePath(String remotePathStr) {
    final parts = parseRemotePathParts(remotePathStr);
    if (parts == null) return null;
    return NetworkConnectionsService.getConnections()
        .where((c) => c.id == parts[0])
        .firstOrNull;
  }

  /// Delete remote://remote(s)
  static Future<bool> deleteRemotePath(String remotePathStr) async {
    try {
      final parts = parseRemotePathParts(remotePathStr);
      if (parts == null) return false;
      final conn = NetworkConnectionsService.getConnections()
          .where((c) => c.id == parts[0])
          .firstOrNull;
      if (conn == null) return false;
      final client = createRemoteClient(conn);
      await client.connect();
      try {
        await client.delete(parts[1], false);
        return true;
      } finally {
        await client.disconnect();
      }
    } catch (e) {
      debugPrint('[Z3nF113] deleteRemotePath error: $e');
      return false;
    }
  }

  /// Rename:// remote files (rename only).
  static Future<bool> renameRemotePath(String remotePathStr, String newName) async {
    try {
      final parts = parseRemotePathParts(remotePathStr);
      if (parts == null) return false;
      final conn = NetworkConnectionsService.getConnections()
          .where((c) => c.id == parts[0])
          .firstOrNull;
      if (conn == null) return false;
      final client = createRemoteClient(conn);
      await client.connect();
      try {
        final parent = _remoteDirname(parts[1]);
        final newPath = parent.endsWith('/') ? '$parent$newName' : '$parent/$newName';
        await client.rename(parts[1], newPath);
        return true;
      } finally {
        await client.disconnect();
      }
    } catch (e) {
      debugPrint('[Z3nF113] renameRemotePath error: $e');
      return false;
    }
  }

  /// Add remote://file to remote clipboard (for remote page browsing).
  void copyRemotePathToClipboard(String remotePathStr, {required bool isCut}) {
    final parts = parseRemotePathParts(remotePathStr);
    if (parts == null) return;
    final conn = NetworkConnectionsService.getConnections()
        .where((c) => c.id == parts[0])
        .firstOrNull;
    if (conn == null) return;
    final item = RemoteFileItem(
      name: _remoteBasename(parts[1]),
      path: parts[1],
      isDirectory: false,
      size: 0,
      modified: DateTime.now(),
    );
    setRemoteClipboard([item], isCut: isCut, connection: conn);
  }

  /// Bulk deletes multiple remote://files and returns the number that has been successfully deleted.
  static Future<int> deleteRemotePaths(List<String> remotePaths) async {
    int deleted = 0;
    // Grouping on connectionId and reducing duplicates.
    final byConn = <String, List<String>>{};
    for (final rp in remotePaths) {
      final parts = parseRemotePathParts(rp);
      if (parts == null) continue;
      (byConn[parts[0]] ??= []).add(parts[1]);
    }
    for (final entry in byConn.entries) {
      final conn = NetworkConnectionsService.getConnections()
          .where((c) => c.id == entry.key)
          .firstOrNull;
      if (conn == null) continue;
      final client = createRemoteClient(conn);
      try {
        await client.connect();
        for (final serverPath in entry.value) {
          try {
            await client.delete(serverPath, false);
            deleted++;
          } catch (e) {
            debugPrint('[Z3nF113] deleteRemotePaths item error: $e');
          }
        }
      } catch (_) {
      } finally {
        try {
          await client.disconnect();
        } catch (_) {}
      }
    }
    return deleted;
  }

  /// Bulk renames multiple remote://files (automatic serial numbering on the same new name).
  /// Returns number of successful renamings.
  static Future<int> renameRemotePaths(List<String> remotePaths, String baseName) async {
    int renamed = 0;
    // Group by connectionId+parentDir, avoid the same name.
    final groups = <String, List<String>>{};
    for (final rp in remotePaths) {
      final parts = parseRemotePathParts(rp);
      if (parts == null) continue;
      final parent = _remoteDirname(parts[1]);
      final key = '${parts[0]}|$parent';
      (groups[key] ??= []).add(rp);
    }
    for (final entry in groups.entries) {
      final sep = entry.key.indexOf('|');
      final connId = entry.key.substring(0, sep);
      final parent = entry.key.substring(sep + 1);
      final conn = NetworkConnectionsService.getConnections()
          .where((c) => c.id == connId)
          .firstOrNull;
      if (conn == null) continue;
      final client = createRemoteClient(conn);
      try {
        await client.connect();
        final ext = pathExtension(baseName);
        final nameNoExt = ext.isEmpty ? baseName : baseName.substring(0, baseName.length - ext.length);
        for (int i = 0; i < entry.value.length; i++) {
          final rp = entry.value[i];
          final parts = parseRemotePathParts(rp);
          if (parts == null) continue;
          final newName = entry.value.length == 1
              ? baseName
              : '$nameNoExt (${i + 1})$ext';
          final newPath = parent.endsWith('/') ? '$parent$newName' : '$parent/$newName';
          try {
            await client.rename(parts[1], newPath);
            renamed++;
          } catch (e) {
            debugPrint('[Z3nF113] renameRemotePaths item error: $e');
          }
        }
      } catch (_) {
      } finally {
        try {
          await client.disconnect();
        } catch (_) {}
      }
    }
    return renamed;
  }

  /// Extended name (including point, lower case).
  static String pathExtension(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0) return '';
    return name.substring(dot).toLowerCase();
  }

  void closeTab(int index) {
    if (_tabs.length <= 1) return;
    if (index < 0 || index >= _tabs.length) return;
    final removed = _tabs[index];
    // Dual-window multi-tab: two panes each need a tab. Only 2 are allowed to close.
    // However, a new tab replacement position will be created immediately to ensure that two panes always have content to show
    // It was a direct return, so the last two labels couldn't be turned off.
    final bool refill = isSplitMultiTabActive && _tabs.length <= 2;
    if (removed.isRemote) {
      removed.remoteClient?.disconnect();
    }
    if (refill) {
      // In situ replacement: The label index remains unchanged, so the pane-> tab map does not need to be reordered.
      // - Closes the inactive label - > Focus remains on the other side;
      // - Turn off the active tag - > The new tab naturally takes over the focus (index is the same as original activated index).
      _tabs[index] = FolderTab(
        id: DateTime.now().millisecondsSinceEpoch.toString(),
        currentPath: _rootPath.isNotEmpty ? _rootPath : '/',
      );
      _persistTabs();
      notifyListeners();
      loadDirectoryForTab(index, _tabs[index].currentPath, showLoading: false);
      return;
    }
    _tabs.removeAt(index);
    if (isSplitMultiTabActive) {
      _remapPaneIndexesAfterRemove(index);
    } else if (_activeTabIndex >= _tabs.length) {
      _activeTabIndex = _tabs.length - 1;
    } else if (_activeTabIndex == index) {
      if (_activeTabIndex >= _tabs.length) {
        _activeTabIndex = _tabs.length - 1;
      }
    } else if (_activeTabIndex > index) {
      _activeTabIndex--;
    }
    _persistTabs();
    notifyListeners();
  }

  void closeOtherTabs() {
    if (_tabs.length <= 1) return;
    // Two panes below the two windows each need a tab, not one.
    if (_enableSplitScreen) {
      _collapseTabsTo(2);
      notifyListeners();
      return;
    }
    final active = activeTab;
    _tabs = [active];
    _activeTabIndex = 0;
    _persistTabs();
    notifyListeners();
  }

  /// Close all tabs:
  /// - Single window mode: only 1 local root directory tab (auto create one after closing).
  /// - dual-window mode: close all and create 2 new local root directory tabs (right and left window one).
  /// Remote tab disconnects when closed.
  void closeAllTabs() {
    for (final t in _tabs) {
      if (t.isRemote) {
        t.remoteClient?.disconnect();
      }
    }
    final root = _rootPath.isNotEmpty ? _rootPath : '/';
    if (_enableSplitScreen) {
      // Dual-window: close all tabs and create two new tabs (left, right one)
      _tabs = [
        FolderTab(
          id: DateTime.now().millisecondsSinceEpoch.toString(),
          currentPath: root,
        ),
        FolderTab(
          id: (DateTime.now().millisecondsSinceEpoch + 1).toString(),
          currentPath: root,
        ),
      ];
      _activeTabIndex = 0;
      _activePaneIndex = 0;
      _paneTabIndexes[0] = 0;
      _paneTabIndexes[1] = 1;
      _persistTabs();
      notifyListeners();
      loadDirectoryForTab(0, _tabs[0].currentPath, showLoading: false);
      loadDirectoryForTab(1, _tabs[1].currentPath, showLoading: false);
    } else {
      // Single window: only one tab (new)
      _tabs = [
        FolderTab(
          id: DateTime.now().millisecondsSinceEpoch.toString(),
          currentPath: root,
        ),
      ];
      _activeTabIndex = 0;
      _activePaneIndex = 0;
      _paneTabIndexes[0] = 0;
      _paneTabIndexes[1] = 0;
      _persistTabs();
      notifyListeners();
      loadDirectoryForTab(0, _tabs[0].currentPath, showLoading: false);
    }
  }

  void duplicateActiveTab() {
    if (_tabs.isEmpty) return;
    final active = activeTab;
    final dup = FolderTab(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      currentPath: active.currentPath,
      currentFiles: List.from(active.currentFiles),
      isRestrictedMode: active.isRestrictedMode,
      needsPermission: active.needsPermission,
      useRootMode: active.useRootMode,
      useShizukuMode: active.useShizukuMode,
      isRootAvailable: active.isRootAvailable,
      scrollPositions: Map.from(active.scrollPositions),
      // Copying tab does not inherit Pinned status, otherwise the user cannot close it by double click
      isPinned: false,
      isRemote: active.isRemote,
      remoteClient: active.remoteClient,
      remoteConnection: active.remoteConnection,
      pathHistory: List<String>.from(active.pathHistory),
      historyIndex: active.historyIndex,
    );
    if (isSplitMultiTabActive) {
      // Dual-window multiple tabs: copy to stand-alone tabs and deliver to the unfocused **pane display,
      // The tab has been activated to keep the window position unchanged.
      _tabs.add(dup);
      _placeTabInInactivePane(_tabs.length - 1);
    } else if (enableSplitScreen && _tabs.length >= 2) {
      // Dual-window does not enable multiple tabs: copy active tab to inactive pane (index 0 or 1),
      // Instead of adding a tab (otherwise the number of tabs > 2, PaneBrowser does not see new tab)
      final inactiveIndex = _activeTabIndex == 0 ? 1 : 0;
      // If pane is not activated, it's nailed.
      if (_tabs[inactiveIndex].isPinned) {
        _tabs.add(dup);
        _activeTabIndex = _tabs.length - 1;
      } else {
        _tabs[inactiveIndex] = dup;
        _activeTabIndex = inactiveIndex;
      }
    } else {
      _tabs.add(dup);
      _activeTabIndex = _tabs.length - 1;
    }
    _persistTabs();
    notifyListeners();
  }

  void togglePinTab(int index) {
    if (index >= 0 && index < _tabs.length) {
      _tabs[index].isPinned = !_tabs[index].isPinned;
      _persistTabs();
      notifyListeners();
    }
  }

  void duplicateTab(int index) {
    if (index >= 0 && index < _tabs.length) {
      final tab = _tabs[index];
      final dup = FolderTab(
        id: DateTime.now().millisecondsSinceEpoch.toString(),
        currentPath: tab.currentPath,
        currentFiles: List.from(tab.currentFiles),
        isRestrictedMode: tab.isRestrictedMode,
        needsPermission: tab.needsPermission,
        useRootMode: tab.useRootMode,
        useShizukuMode: tab.useShizukuMode,
        isRootAvailable: tab.isRootAvailable,
        scrollPositions: Map.from(tab.scrollPositions),
        isPinned: tab.isPinned,
        pathHistory: List<String>.from(tab.pathHistory),
        historyIndex: tab.historyIndex,
      );
      _tabs.insert(index + 1, dup);
      _activeTabIndex = index + 1;
      _persistTabs();
      notifyListeners();
    }
  }

  void setActiveTab(int index) {
    if (index < 0 || index >= _tabs.length) return;
    if (isSplitMultiTabActive) {
      // Dual-window multi-tab: consistently follows "active tabs keep window positions unchanged, no side windows are activated to be replaced".
      // 1) The clicked tab has been displayed in the focus pane (i.e. it is currently active tag)-> without change;
      // 2) Clicked tabs are being displayed in unfocused pane-> to focus only and the contents of both windows remain in place;
      // 3) The clicked tab was not displayed by any pane - > to the unfocused pane replacement and cut the focus.
      final otherPane = _activePaneIndex == 0 ? 1 : 0;
      if (index == _paneTabIndexes[_activePaneIndex]) {
        // Scenario 1: Current active label, remain as it is.
        _activeTabIndex = index;
      } else if (index == _paneTabIndexes[otherPane]) {
        // Scenario 2: Show the window on the other side, shift focus only. Both sides remain in place.
        if (index != _activeTabIndex) clearSelection();
        _activePaneIndex = otherPane;
        _activeTabIndex = index;
      } else {
        // Scenario 3: Currently not shown, to unfocused pane replacement (active tab position unchanged)
        clearSelection();
        _placeTabInInactivePane(index);
      }
      _persistTabs();
      notifyListeners();
      // Cutting past tabs may be restored (never listed), followed by one listing,
      // Otherwise, the window under the two windows is a blank.
      ensureTabContentLoaded(_activeTabIndex);
      return;
    }
    if (index != _activeTabIndex) {
      clearSelection();
    }
    _activeTabIndex = index;
    _persistTabs();
    notifyListeners();
    // The recreated tabs (remember last time the folder was opened) were only listed first init.
    // The rest will be added to the list when you cut over and avoid "no content shown, manually refreshed".
    ensureTabContentLoaded(_activeTabIndex);
  }

  /// Modify pane-> tab map after closing tab:
  /// Index as a whole forward and reallocate an unoccupied tab to the missing pane.
  void _remapPaneIndexesAfterRemove(int removedIndex) {
    if (_tabs.isEmpty) {
      _activeTabIndex = 0;
      _paneTabIndexes[0] = 0;
      _paneTabIndexes[1] = 0;
      return;
    }
    final maxIndex = _tabs.length - 1;
    for (int i = 0; i < _paneTabIndexes.length; i++) {
      final v = _paneTabIndexes[i];
      if (v == removedIndex) {
        _paneTabIndexes[i] = _findFreeTabIndex(i);
      } else if (v > removedIndex) {
        _paneTabIndexes[i] = v - 1;
      }
    }
    // Two panes are not allowed to point to the same tab
    if (_paneTabIndexes[0] == _paneTabIndexes[1] && maxIndex > 0) {
      _paneTabIndexes[1] = _findFreeTabIndex(1);
    }
    for (int i = 0; i < _paneTabIndexes.length; i++) {
      _paneTabIndexes[i] = _paneTabIndexes[i].clamp(0, maxIndex);
    }
    _activeTabIndex = _paneTabIndexes[_activePaneIndex].clamp(0, maxIndex);
  }

  /// Find a tab index for [forPane] that is not occupied by another pane.
  int _findFreeTabIndex(int forPane) {
    final other = forPane == 0 ? 1 : 0;
    final used = (other >= 0 && other < _paneTabIndexes.length) ? _paneTabIndexes[other] : -1;
    if (_tabs.isEmpty) return 0;
    for (int i = 0; i < _tabs.length; i++) {
      if (i != used) return i;
    }
    return 0;
  }

  /// dual-window multi-tab: give [index] to the current **unfocused ** pane display (for former pane)
  /// , and to focus on the pane; otherwise activated (focus) tabs maintain their windows
  /// Position unchanged.
  ///
  /// This is a uniform action for "New Tab / Switch to Current UnExposed Tabs": The new tab replaces
  /// ** Not activated ** The window on the other side is activated.
  void _placeTabInInactivePane(int index) {
    if (index < 0 || index >= _tabs.length) return;
    final inactivePane = _activePaneIndex == 0 ? 1 : 0;
    _paneTabIndexes[inactivePane] = index;
    _activePaneIndex = inactivePane;
    _activeTabIndex = index;
  }

  /// Tab Persistence Defibrillation: Each navigation is triggered by fast continuous navigation (up/back/cut directory)
  /// _persistTabs, jsonEncode + SharedPreferences writing disk into string redundancies. Merge here
  ///500ms for continuous calls to write once; only the most recent 500ms were lost when applied
  /// Navigator position, acceptable.
  Timer? _persistTabsDebounce;

  void _persistTabs() {
    _persistTabsDebounce?.cancel();
    _persistTabsDebounce = Timer(const Duration(milliseconds: 500), () {
      _persistTabsNow();
    });
  }

  void _persistTabsNow() {
    final list = _tabs.map((t) => {
      'id': t.id,
      'currentPath': t.currentPath,
      'isPinned': t.isPinned,
      'pathHistory': t.pathHistory.take(60).toList(),
      'historyIndex': t.historyIndex,
    }).toList();
    PreferencesService.saveSavedTabs(list);
  }

  // --- Active Tab Delegations ---
  // currentFiles Filter Cache: directory_screen calls the getter once in build
  // Repeatedly, every full table in filter mode where().toList() is copied by O(n). In Source List +
  // Filtering version number "is invalid" (currentFiles is always replaced as a whole, unin situally modified).
  List<FileItemModel>? _filteredFilesCacheSource;
  int? _filteredFilesCacheVersion;
  List<FileItemModel>? _filteredFilesCacheResult;

  List<FileItemModel> get currentFiles {
    final items = activeTab.currentFiles;
    if (_categoryFilter.isEmpty && !_excludeDotPrefixedFiles) return items;
    final version = Object.hash(_categoryFilterVersion, _excludeDotVersion);
    if (identical(_filteredFilesCacheSource, items) &&
        _filteredFilesCacheVersion == version &&
        _filteredFilesCacheResult != null) {
      return _filteredFilesCacheResult!;
    }
    final result = items.where((f) {
      if (matchesAnyCategory(_categoryFilter, f) == false) return false;
      if (_excludeDotPrefixedFiles && isDotPrefixedPath(f.path)) return false;
      return true;
    }).toList();
    _filteredFilesCacheSource = items;
    _filteredFilesCacheVersion = version;
    _filteredFilesCacheResult = result;
    return result;
  }

  /// Returns the list of files that a tab should display on the interface: "filter by category" based on the original list.
  /// Folders are always kept to continue navigation, only files are filtered according to selected categories. Single/ dual-window sharing
  /// Same global [_categoryFilter], so both panels are sync filtered without reloading the directory.
  /// Filter results cache by "source list reference + filter version number" (same as currentFiles getter):
  /// pane_browser Called with thousands of files x high frequency zeroy without cache
  /// where(). toList() is O(n) Scan + Whole Table Allocation.
  final Map<String, (List<FileItemModel>, int, List<FileItemModel>)>
      _displayFilesCache = {};

  List<FileItemModel> getDisplayFilesForTab(FolderTab tab) {
    final items = tab.currentFiles;
    if (_categoryFilter.isEmpty && !_excludeDotPrefixedFiles) return items;
    final version = Object.hash(_categoryFilterVersion, _excludeDotVersion);
    final cached = _displayFilesCache[tab.id];
    if (cached != null && identical(cached.$1, items) && cached.$2 == version) {
      return cached.$3;
    }
    final result = items.where((f) {
      if (matchesAnyCategory(_categoryFilter, f) == false) return false;
      if (_excludeDotPrefixedFiles && isDotPrefixedPath(f.path)) return false;
      return true;
    }).toList();
    _displayFilesCache[tab.id] = (items, version, result);
    return result;
  }
  String get currentPath => activeTab.currentPath;
  bool get isLoading => activeTab.isLoading;
  bool get isRestrictedMode => activeTab.isRestrictedMode;
  bool get needsPermission => activeTab.needsPermission;
  bool get useRootMode => activeTab.useRootMode;
  bool get useShizukuMode => activeTab.useShizukuMode;
  bool get isRootAvailable => activeTab.isRootAvailable;
  Set<String> get selectedPaths => activeTab.selectedPaths;
  bool get isSelectionMode => selectedPaths.isNotEmpty;

  // Pathbar Manual Edition (cross-component sharing for home_screen returns key to judge whether to stay on page viewing)
  bool _isPathEditing = false;
  bool get isPathEditing => _isPathEditing;
  void setPathEditing(bool value) => _isPathEditing = value;
  void exitPathEditing() => _isPathEditing = false;


  // --- Global Clipboard (multi-task) ---
  // Each copy/ cut = one task (ClipboardTask), plus _clipboardTasks (ceiling 20,
  // Beyond auto-remove the oldest) ... Panels are shown by task grouping and split lines between tasks; can be specified when pasted
  // A task is pasted separately (issue #36: multiple copying/cutting cumulative storage, selection of tasks to paste at target).
  //
  // Can not delete folder: %s: No such folder
  // （_clipboardPaths/_isCut/_isRemoteClipboard/_remoteClipboardItems/...），
  // This field is always equal to the latest task; target tasks are posted in the activity field and then paste when a given task is pasted.
  static const int _maxClipboardTasks = 20;
  final List<ClipboardTask> _clipboardTasks = [];

  final List<String> _clipboardPaths = [];
  bool _isCut = false;
  String? _sourceArchiveForCut;
  List<String>? _internalSourcePathsForCut;

  // Remote Clipboard support (active field)
  bool _isRemoteClipboard = false;
  final List<RemoteFileItem> _remoteClipboardItems = [];
  NetworkConnectionModel? _remoteClipboardConnection;

  List<ClipboardTask> get clipboardTasks => List.unmodifiable(_clipboardTasks);
  bool get hasClipboard => _clipboardTasks.isNotEmpty;
  List<String> get clipboardPaths => _clipboardPaths;
  bool get isCut => _isCut;
  bool get isRemoteClipboard => _isRemoteClipboard;
  List<RemoteFileItem> get remoteClipboardItems => _remoteClipboardItems;
  NetworkConnectionModel? get remoteClipboardConnection => _remoteClipboardConnection;

  /// Load the task into the "active clipboard" field (paste these fields).
  void _loadTaskIntoActive(ClipboardTask task) {
    _clipboardPaths
      ..clear()
      ..addAll(task.paths);
    _isRemoteClipboard = task.isRemote;
    _remoteClipboardItems.clear();
    if (task.isRemote) {
      _remoteClipboardItems.addAll(task.remoteItems ?? const []);
    }
    _remoteClipboardConnection = task.remoteConnection;
    _isCut = task.isCut;
    _sourceArchiveForCut = task.sourceArchive;
    _internalSourcePathsForCut = task.internalSourcePaths;
  }

  /// Clear "active clipboard" field only, without moving the task list (paste internal cleanup of links);
  /// Task removes from pasteClipboardTask/pasteFile packaging)
  void _clearActiveClipboard() {
    _clipboardPaths.clear();
    _isRemoteClipboard = false;
    _remoteClipboardItems.clear();
    _remoteClipboardConnection = null;
    _isCut = false;
    _sourceArchiveForCut = null;
    _internalSourcePathsForCut = null;
  }

  void _appendTask(ClipboardTask task) {
    _clipboardTasks.add(task);
    if (_clipboardTasks.length > _maxClipboardTasks) {
      _clipboardTasks.removeAt(0);
    }
    _loadTaskIntoActive(task);
    notifyListeners();
  }

  void setClipboard(List<String> paths, {required bool isCut, String? sourceArchive, List<String>? internalSourcePaths}) {
    _appendTask(ClipboardTask(
      paths: List.of(paths),
      isCut: isCut,
      sourceArchive: sourceArchive,
      internalSourcePaths: internalSourcePaths,
      isRemote: false,
    ));
  }

  void setRemoteClipboard(List<RemoteFileItem> items, {required bool isCut, required NetworkConnectionModel connection}) {
    _appendTask(ClipboardTask(
      paths: const [],
      isCut: isCut,
      isRemote: true,
      remoteItems: List.of(items),
      remoteConnection: connection,
    ));
  }

  /// Remove the specified task; if the active task is removed, the activity field returns to the latest task.
  void removeClipboardTask(int index) {
    if (index < 0 || index >= _clipboardTasks.length) return;
    _clipboardTasks.removeAt(index);
    if (_clipboardTasks.isNotEmpty) {
      _loadTaskIntoActive(_clipboardTasks.last);
    } else {
      _clearActiveClipboard();
    }
    notifyListeners();
  }

  void clearClipboard() {
    _clipboardTasks.clear();
    _clearActiveClipboard();
    notifyListeners();
  }

  /// Cut local files to remote and refresh the source local directory.
  /// Accurately matching currentPath = local tab in source directory and reloading to move
  /// The original file immediately disappeared from the source browser (no manual update is required).
  Future<void> refreshLocalSourceAfterCut(List<String> sourcePaths) async {
    if (sourcePaths.isEmpty) return;
    // Cut media lists as soon as they are finished and prevent the files that have been removed from category pages
    MediaProvider.instance?.pruneDeletedMediaPaths(sourcePaths);
    final sourceDir = p.dirname(sourcePaths.first);
    for (int i = 0; i < _tabs.length; i++) {
      if (!_tabs[i].isRemote && _tabs[i].currentPath == sourceDir) {
        try {
          await loadDirectoryForTab(i, sourceDir, showLoading: false, clearCache: true);
        } catch (e) {
          debugPrint('Failed to refresh local source tab: $e');
        }
        break;
      }
    }
  }

  final Set<String> _highlightedPaths = {};
  Set<String> get highlightedPaths => _highlightedPaths;

  final Set<String> _forceHighlightedPaths = {};
  Set<String> get forceHighlightedPaths => _forceHighlightedPaths;

  bool _shouldScrollToHighlight = false;
  bool get shouldScrollToHighlight => _shouldScrollToHighlight;

  void resetScrollToHighlight() {
    _shouldScrollToHighlight = false;
  }

  void setHighlightedPaths(List<String> paths) {
    _highlightedPaths.clear();
    _highlightedPaths.addAll(paths);
    _forceHighlightedPaths.clear();
    _forceHighlightedPaths.addAll(paths);
    _shouldScrollToHighlight = true;
  }

  Future<void> showFileInLocation(String filePath) async {
    final parentPath = p.dirname(filePath);
    await loadDirectory(parentPath);
    _highlightedPaths.clear();
    _highlightedPaths.add(filePath);
    _forceHighlightedPaths.clear();
    _forceHighlightedPaths.add(filePath);
    _shouldScrollToHighlight = true;
    notifyListeners();
    // Persistence Highlight: no more 2s Timer auto-cleanup. Clear time:
    // 1) User Load Other Directory (_highlightedPaths.clear() has been triggered at loadDirectory Path Change)
    // 2) User opens/ operates other files (openFile _highlightedPaths.clear())
    // 3) overwrite when again calling setHighlightedPaths / showFileInLocation
  }

  /// Opens the remote tab with which remote://file is connected and locates it to its parent directory (category page "see location of file").
  Future<void> showRemoteFileInLocation(String remotePathStr) async {
    final parts = parseRemotePathParts(remotePathStr);
    if (parts == null) return;
    final conn = NetworkConnectionsService.getConnections()
        .where((c) => c.id == parts[0])
        .firstOrNull;
    if (conn == null) return;
    final client = createRemoteClient(conn);
    try {
      await client.connect();
    } catch (e) {
      debugPrint('[Z3nF113] showRemoteFileInLocation connect error: $e');
      return;
    }
    await openRemoteTab(client, conn);
    final parent = _remoteDirname(parts[1]);
    if (parent.isNotEmpty && parent != parts[1]) {
      try {
        await loadDirectory(parent);
      } catch (_) {}
    }
    _highlightedPaths.clear();
    _highlightedPaths.add(remotePathStr);
    _forceHighlightedPaths.clear();
    _forceHighlightedPaths.add(remotePathStr);
    _shouldScrollToHighlight = true;
    notifyListeners();
    // Perseverance Highlight (until next load directory / / open other files automatically clear, logical with showFileInLocation)
  }

  String _rootPath = '';
  String get rootPath => _rootPath;

  // Path history has been migrated to FolderTab, with each pane in two-window mode having an independent history.
  // Avoid mixing left/right window paths leading to the question of "Runback to local path in remote windows".

  /// Is it possible to “fall back” ... consistent with the real capabilities of [goBack]:
  /// - When there is a previous location in the historical stack (historyIndex > 0) it will certainly be possible to back off;
  /// - [goBack] backs up to the parent's directory when history is exhausted but not currently in the root directory and can therefore be considered a step backwards.
  ///
  /// v1.1.41 Only historyIndex > 0 is judged, resulting in "Placebacked deep directory buttons are all ash, but
  /// System Return Keys Back Same Paradigm.
  bool get canGoBack {
    final tab = activeTab;
    if (tab.historyIndex > 0) return true;
    if (tab.isRemote) return true;
    return tab.currentPath.isNotEmpty && tab.currentPath != _rootPath;
  }

  /// Whether to "up " . Based on the current path: a parent directory can be Navigated as long as the root directory is not stored...
  /// Reference Windows resource manager: Up = parent directory entering the current directory and recording it in history.
  bool get canGoUp {
    final tab = activeTab;
    if (tab.isRemote) return true;
    return tab.currentPath.isNotEmpty && tab.currentPath != _rootPath;
  }

  bool get canGoForward {
    final tab = activeTab;
    return tab.historyIndex >= 0 && tab.historyIndex < tab.pathHistory.length - 1;
  }

  /// returns the parent directory of [path] (do not change the object). '/' Keep with an empty string; local path does not
  /// Crossing the store root directory.
  String _parentOf(String path) {
    if (path.isEmpty || path == '/') return path;
    // Zip:// Virtual Path: Zip Inside Upwards; Compressed Root Top Level is the Zip File
    // Real directory -- same as expected by the user "Return/Up" (goBack History House Exhausted, goUp)
    // It's all here.
    if (path.startsWith('zip://')) {
      final (zipPath, internalDir) = FileUtils.parseZipVirtualPath(path);
      if (internalDir.isEmpty) return p.dirname(zipPath);
      final segs = internalDir.substring(0, internalDir.length - 1).split('/')..removeLast();
      return FileUtils.buildZipVirtualPath(zipPath, segs.join('/'));
    }
    // Remote/remote encryption directory: the parent directory needs to close above the "connect root" and always gets legal
    // `remote://{connId}|{serverPath}` (not even from cryptremote://upgrade to normal remote)
    // View, avoid construction of empty service end path leading to mount point resolution failed / WebDAV column directory hanging)
    if (path.startsWith('remote://') || path.startsWith('cryptremote://')) {
      final remoteParent = _remoteParentPath(path);
      return remoteParent ?? path; // Connected root: Back to itself (upstream cut to local tab)
    }
    final parent = p.dirname(path);
    var resolved = parent.isEmpty ? '/' : parent;
    // Windows: The upper level of Disk Root (e.g. 'D:\') is virtual "this computer root"/'.
    // P (windows style context) the dirname on the board is its own, and if it doesn't intercept, it'll be stuck on the plate.
    if (Platform.isWindows && RegExp(r'^[A-Za-z]:[\\/]?$').hasMatch(resolved)) {
      return '/';
    }
    // Return to yourself when local path crosses root directory (e.g. /storage/emulated/0->/storage/emulated)
    if (!activeTab.isRemote && resolved.length < _rootPath.length) return path;
    return resolved;
  }

  /// Calculate the parent directory navigation path for remote/remote encrypted virtual paths.
  ///
  /// Rule: Detract the service-end path after `|` for dirdname; if it has reached the connection root (dirname is `/` or empty),
  /// returns normal remote root `remote://{connId}|/` (never returns empty serviceend path cryptremote://,
  /// Otherwise `_buildRemoteMountForPath` returns null, directory to error)
  /// All drops from `cryptremote://` up to normal `remote://`, allowing the browser automatic recognition view to take over.
  ///
  /// returns null only when the path does not contain `|` (non-telepath), the caller should take its own turn.
  static String? _remoteParentPath(String path) {
    final barIdx = path.indexOf('|');
    if (barIdx < 0) return null;
    final schemePart = path.substring(0, barIdx); // 'remote://connId' / 'cryptremote://connId'
    final at = schemePart.indexOf('://');
    if (at < 0) return null;
    final connId = schemePart.substring(at + 3);
    final serverPath = path.substring(barIdx + 1);
    final parentServer = p.posix.dirname(serverPath.isEmpty ? '/' : serverPath);
    if (parentServer == '/' || parentServer.isEmpty) {
      return 'remote://$connId|/';
    }
    return 'remote://$connId|$parentServer';
  }

  /// Test accessor: Path calculation for exposure to [_remoteParentPath] for navigation regression testing
  /// (The "up/back" after remote decrypting needs to land on the legal `remote://` path, otherwise it will freeze).
  @visibleForTesting
  static String? remoteParentPathForTest(String path) => _remoteParentPath(path);

  /// Open Accessor: "Parent Navigable Path" for [path], zp:// perception (internal commissioning [_parentOf]).
  ///
  /// for browsing page `...` returns parent directory entries, dual-window-up buttons etc.**
  /// UI Use: For zip://virtual path p.dirname to cut the virtual path (internal after dropping `|`)
  //This is where we have to go.
  String navigationParentPath(String path) => _parentOf(path);

  /// Returns the root path of the current tab: remote access to your own rootPath (e. g. SMB/WebDAV shared)
  /// Root may not be '/', in the middle of '/ '; local to store root directories.
  String get _activeTabRoot {
    final tab = activeTab;
    if (!tab.isRemote) return _rootPath;
    final rp = tab.remoteConnection?.rootPath;
    return (rp != null && rp.isNotEmpty) ? rp : '/';
  }

  /// Open Accessor: The Root Path of the current tab.
  ///
  /// Root of remote connection** may not be `/`** (e. g. WebDAV connected to `192.168.100.1:5244/dav`)
  //`/dav` in / `rootPath`. UI (Breadwrecks, etc.) If you always look at the root as a `/`, the point is that
  /// Request to Beyond Connection (`http://host/` instead of `http://host/dav/`-> Not Back
  /// (User feedback: WebDAV "Dav Bread Dump can't return to the list of disks.")
  String get activeRootPath => _activeTabRoot;

  /// Bread crumbs "Label + Target Path" calculation (pure function: UI shared with regression test).
  ///
  ///[remoteRoot] is the root of the current tab: remote = connected rootPath (** may not be `/`**, e.g.
  ///WebDAV Saves `/dav` from `192.168.100.1:5244/dav` as rootPath, local = `/`.
  /// The root of the connection is always used as a starting point to add paragraph by paragraph ** never generating `/` target ** - otherwise, the point root would be requested
  /// Unconnected (`http://host/` instead of `http://host/dav/`)-> Not Back
  /// (User feedback: WebDAV "Dav Bread Dump can't return to the list of disks.")
  ///
  /// Publicly rather than `@visibleForTesting`: UI (`directory_screen`) and back-to-back testing.
  /// Marking `@visibleForTesting` makes it possible to call the production code.
  /// `invalid_use_of_visible_for_testing_member` (warning in analyze, only for testing).
  static ({List<String> labels, List<String> targets}) breadcrumbPaths({
    required String currentPath,
    required bool isRemoteTab,
    required String remoteRoot,
    String connName = '',
    String rootLabel = 'Root',
    /// Display path for local branch **labels** only.
    ///
    /// Conflict scenes (with the same name as a recreated directory)
    /// **Medical physical path** (e. g. `/DCIM/jX0p4...`, plainNameClash entry straight to), bread crumbs
    /// Direct item displays a string of encrypted messages. Enter the decrypted virtual path (with currentPath **)
    /// Unanimous**, just paragraph-by-paragraph renaming) allows Labors to display a specified name. targets always by
    /// [currentPath] Calculating - Navigation must continue with the physical path: Virtual path will be
    /// `resolvePhysicalPath`'s "Expected Existence" short-circuit is hijacked on the specified list.
    String? displayPath,
  }) {
    final bool isRemotePath = currentPath.startsWith('remote://') ||
        currentPath.startsWith('cryptremote://');

    // Zip:// Virtual Path: Bread Shape = archive File Name + Internal Directory at Levels with the same goal as legal
    // Zip:// Virtual Path. If you press '/' to directly cut currentPath gets 'zip:',
    // The '/a/b.zip - sub' piece of garbage (pointing in by logic outside the zip branch or misreporting).
    if (currentPath.startsWith('zip://')) {
      final (zipPath, internalDir) = FileUtils.parseZipVirtualPath(currentPath);
      final zipName = p.basename(zipPath);
      final segs = internalDir.split('/').where((n) => n.isNotEmpty).toList();
      return (
        labels: [zipName, ...segs],
        targets: [
          FileUtils.buildZipVirtualPath(zipPath, ''),
          for (int k = 0; k < segs.length; k++)
            FileUtils.buildZipVirtualPath(zipPath, segs.sublist(0, k + 1).join('/')),
        ],
      );
    }

    var root = '/';
    if (isRemoteTab) {
      root = remoteRoot;
      if (root.isEmpty) root = '/';
      if (!root.startsWith('/')) root = '/$root';
      if (root.length > 1 && root.endsWith('/')) {
        root = root.substring(0, root.length - 1);
      }
    }
    final String suffix = root == '/' ? '' : root;

    String rel(String abs) {
      if (suffix.isEmpty) return abs;
      if (abs == suffix) return '';
      if (abs.startsWith('$suffix/')) return abs.substring(suffix.length);
      return abs;
    }

    if (isRemoteTab && isRemotePath) {
      final barIdx = currentPath.indexOf('|');
      final prefix = currentPath.substring(0, barIdx + 1);
      final serverPath = currentPath.substring(barIdx + 1);
      final segs = rel(serverPath).split('/').where((n) => n.isNotEmpty).toList();
      return (
        labels: [
          if (connName.isNotEmpty) connName else currentPath.substring(0, barIdx),
          ...segs,
        ],
        targets: [
          '$prefix${suffix.isEmpty ? '/' : suffix}',
          for (int k = 0; k < segs.length; k++)
            '$prefix${suffix.isEmpty ? '' : suffix}/${segs.sublist(0, k + 1).join('/')}',
        ],
      );
    }
    if (isRemoteTab && !isRemotePath) {
      final segs = rel(currentPath).split('/').where((n) => n.isNotEmpty).toList();
      return (
        labels: [
          if (connName.isNotEmpty)
            connName
          else if (suffix.isEmpty)
            rootLabel
          else
            suffix.split('/').last,
          ...segs,
        ],
        targets: [
          root,
          for (int k = 0; k < segs.length; k++)
            '${suffix.isEmpty ? '' : suffix}/${segs.sublist(0, k + 1).join('/')}',
        ],
      );
    }
    // Windows Local Path: Root is Virtual "The Computer" (`/') and Disk is the first segment.
    // POSIX cannot go below -- 'D:\admin\Documents' press '/' to cut into an entire section,
    // And the target spells out '/D:\...' contamination paths (precursive slants cause exists to fail into restricted mode).
    // Here, press [\\/]+] to generate a real navigational path with p.windows.join.
    if (!isRemoteTab && RegExp(r'^[A-Za-z]:').hasMatch(currentPath)) {
      final segs = currentPath
          .split(RegExp(r'[\\/]+'))
          .where((n) => n.isNotEmpty)
          .toList();
      if (segs.isEmpty) {
        return (labels: [rootLabel], targets: ['/']);
      }
      var acc = '${segs.first}\\';
      final targets = <String>['/', acc];
      for (int k = 1; k < segs.length; k++) {
        acc = p.windows.join(acc, segs[k]);
        targets.add(acc);
      }
      return (labels: [rootLabel, ...segs], targets: targets);
    }
    // Local path: `/` rooted in paragraph by segment.
    //
    // - Label must match target**: UI with `List.generate(labels.length)` and press the same
    // `targets[index]`. In the history of this place, Labors is one less than Targets.
    // Label), so ** Each tab is misdirected to the next level of ** path - user feedback
    // "When opening the /storage/emulated/0 subdirectories, order bread crumbs and `0` jump to /storage/emulated."
    // That's it.
    // displayPath is consistent with the number of currentPath paragraphs (paragraph-by-paragraph decryption without structural change), Labors/Targets
    // It's still the same.
    final segs = (displayPath ?? currentPath)
        .split('/')
        .where((n) => n.isNotEmpty)
        .toList();
    return (
      labels: [rootLabel, ...segs],
      targets: [
        '/',
        for (int k = 0; k < segs.length; k++) '/${segs.sublist(0, k + 1).join('/')}',
      ],
    );
  }

  /// Highlighting of a directory that has just left, automatically de-lighted after 2 seconds (visual feedback on return/navigation).
  void _highlightExited(String exited) {
    if (exited.isEmpty) return;
    _highlightedPaths.add(exited);
    notifyListeners();
    Timer(const Duration(milliseconds: 2000), () {
      if (_highlightedPaths.remove(exited)) notifyListeners();
    });
  }

  void _pushPathToHistory(String path) {
    final tab = activeTab;
    if (path.isEmpty) return;
    // Refresh in situ / Reload the current location: History is not moving at all.
    // The forward history is emptied, and the forward buttons are gone.
    if (tab.historyIndex >= 0 &&
        tab.historyIndex < tab.pathHistory.length &&
        tab.pathHistory[tab.historyIndex] == path) {
      return;
    }
    // If the current is not the last place in history, cut the back of history (user navigates from middle position to new path)
    if (tab.historyIndex < tab.pathHistory.length - 1) {
      tab.pathHistory.removeRange(tab.historyIndex + 1, tab.pathHistory.length);
    }
    // Add only if the path is different from the current last
    if (tab.pathHistory.isEmpty || tab.pathHistory.last != path) {
      tab.pathHistory.add(path);
    }
    tab.historyIndex = tab.pathHistory.length - 1;
    // Limiting the length of history and avoiding long-term use of capless growth (while sustaining volume control)
    const int maxHistory = 60;
    if (tab.pathHistory.length > maxHistory) {
      final removeCount = tab.pathHistory.length - maxHistory;
      tab.pathHistory.removeRange(0, removeCount);
      tab.historyIndex = (tab.historyIndex - removeCount).clamp(0, tab.pathHistory.length - 1).toInt();
    }
  }

  /// The time-consuming "back to the parent's directory" in history: insert the parent directory before the current position**, instead of adding it
  /// End. Keep going back all the way up and "go" back to that subdirector.
  /// re-entry syntax. v1.1.41 Add a new history with recordHistory:true
  /// And cut the forward staircase and then degenerate into a ping-pong phenomenon of "get back to the parent's directory and then go back to subdirectorate."
  void _pushParentBeforeCurrent(String parent) {
    final tab = activeTab;
    if (tab.pathHistory.isEmpty) {
      if (tab.currentPath.isNotEmpty) tab.pathHistory.add(tab.currentPath);
      tab.historyIndex = 0;
    }
    if (tab.historyIndex < 0) tab.historyIndex = 0;
    if (tab.historyIndex >= tab.pathHistory.length) {
      tab.pathHistory.add(parent);
      tab.historyIndex = tab.pathHistory.length - 1;
      return;
    }
    // Fill the current path first when the current location of the historical repository is not consistent with the true current path (e.g., when the tab is restored)
    if (tab.pathHistory[tab.historyIndex] != tab.currentPath) {
      tab.pathHistory.insert(tab.historyIndex + 1, tab.currentPath);
    }
    tab.pathHistory.insert(tab.historyIndex, parent);
    // historyIndex remains unchanged. Insert and point to the parent directory
  }

  /// Backward: back to the previous position in navigation history (reference Windows resource manager).
  ///
  /// Unlike "up": backsliding is based on the time line for browsing history, not necessarily the parent directory.
  /// For example: from /A into /AH1PH/B/PMH3PH, back - > /TH4PH/GH5PH; then back- >/A.
  ///
  /// History store is empty and back to old behavior (navigation to parent directory) to ensure that the border is still available.
  ///
  /// Return value: True indicates that a navigation has been performed; false means there is no back position.
  Future<bool> goBack() async {
    final tab = activeTab;
    // Take a priority back to the history store.
    if (tab.historyIndex > 0) {
      tab.historyIndex--;
      final prevPath = tab.pathHistory[tab.historyIndex];
      final exited = tab.currentPath;
      await loadDirectory(prevPath, showLoading: false, recordHistory: false);
      _highlightExited(exited);
      notifyListeners();
      return true;
    }
    // History Retrieval to Old Behaviour: Navigating to Parent Directory
    if (tab.isRemote) {
      if (tab.currentPath == _activeTabRoot) {
        return _switchToLocalTabOrRoot();
      }
      final parent = _parentOf(tab.currentPath);
      if (parent != tab.currentPath) {
        final exited = tab.currentPath;
        _pushParentBeforeCurrent(parent);
        await loadDirectory(parent, showLoading: false, recordHistory: false);
        _highlightExited(exited);
        return true;
      }
      return _switchToLocalTabOrRoot();
    } else {
      if (tab.currentPath.isEmpty || tab.currentPath == _rootPath) {
        return false;
      }
      final parent = _parentOf(tab.currentPath);
      if (parent == tab.currentPath) return false;
      final exited = tab.currentPath;
      _pushParentBeforeCurrent(parent);
      await loadDirectory(parent, showLoading: false, recordHistory: false);
      _highlightExited(exited);
      return true;
    }
  }

  /// Upward: Navigate to the parent directory of the current directory and record it in history (reference Windows resource manager).
  ///
  /// Unlike "backward": always go up to the parent directory, regardless of browsing history.
  /// Upwards will add the parent directory to the history store and can then go back to the current directory.
  ///
  /// Return value: True indicates that a navigation has been performed; false indicates that the root directory is not up.
  Future<bool> goUp() async {
    final tab = activeTab;
    if (tab.isRemote) {
      if (tab.currentPath == _activeTabRoot) {
        return _switchToLocalTabOrRoot();
      }
      final parent = _parentOf(tab.currentPath);
      if (parent != tab.currentPath) {
        final exited = tab.currentPath;
        await loadDirectory(parent, showLoading: false, recordHistory: true);
        _highlightExited(exited);
        return true;
      }
      return _switchToLocalTabOrRoot();
    } else {
      if (tab.currentPath.isEmpty || tab.currentPath == _rootPath) {
        return false;
      }
      final parent = _parentOf(tab.currentPath);
      if (parent == tab.currentPath) return false;
      final exited = tab.currentPath;
      await loadDirectory(parent, showLoading: false, recordHistory: true);
      _highlightExited(exited);
      return true;
    }
  }

  /// Switch to local view tab (position to its current directory) when the remote root directory returns
  /// Remote Root Directory returns -> Local Root Directory navigation experience. If there is no local tab, return false
  /// (to be dealt with by the upper layer in its original logic, e.g. to switch to a category page)
  Future<bool> _switchToLocalTabOrRoot() async {
    for (int i = 0; i < _tabs.length; i++) {
      if (!_tabs[i].isRemote) {
        _activeTabIndex = i;
        notifyListeners();
        return true;
      }
    }
    return false;
  }

  Future<bool> goForward() async {
    if (!canGoForward) return false;
    final tab = activeTab;
    // Forward History Index
    tab.historyIndex++;
    final nextPath = tab.pathHistory[tab.historyIndex];
    await loadDirectory(nextPath, showLoading: false, recordHistory: false);
    notifyListeners();
    return true;
  }

  void saveScrollOffset(String path, double offset) {
    if (path.isNotEmpty) {
      activeTab.scrollPositions[path] = offset;
    }
  }

  double getSavedScrollOffset(String path) {
    return activeTab.scrollPositions[path] ?? 0.0;
  }

  List<StorageVolume> _storageVolumes = [];
  List<StorageVolume> get storageVolumes => _storageVolumes;

  int _totalStorageBytes = 0;
  int _usedStorageBytes = 0;
  int _rawTotalStorageBytes = 0;
  int _rawUsedStorageBytes = 0;

  int get totalStorageBytes => _totalStorageBytes;
  int get usedStorageBytes => _usedStorageBytes;
  int get rawTotalStorageBytes => _rawTotalStorageBytes;
  int get rawUsedStorageBytes => _rawUsedStorageBytes;
  double get storageUsedPercentage => _totalStorageBytes == 0 ? 0.0 : (_usedStorageBytes / _totalStorageBytes);
  double get rawStorageUsedPercentage => _rawTotalStorageBytes == 0 ? 0.0 : (_rawUsedStorageBytes / _rawTotalStorageBytes);

  Future<void> updateStorageSpace() async {
    final space = await RootShizukuService.getStorageSpace();
    if (space != null) {
      final rawTotal = space['totalBytes'] ?? 0;
      final rawUsed = space['usedBytes'] ?? 0;

      _rawTotalStorageBytes = rawTotal;
      _rawUsedStorageBytes = rawUsed;

      if (rawTotal > 0) {
        final double rawTotalGb = rawTotal / (1024 * 1024 * 1024);
        double marketingGb = rawTotalGb;

        if (rawTotalGb <= 8) {
          marketingGb = 8.0;
        } else if (rawTotalGb <= 16) {
          marketingGb = 16.0;
        } else if (rawTotalGb <= 32) {
          marketingGb = 32.0;
        } else if (rawTotalGb <= 64) {
          marketingGb = 64.0;
        } else if (rawTotalGb <= 128) {
          marketingGb = 128.0;
        } else if (rawTotalGb <= 256) {
          marketingGb = 256.0;
        } else if (rawTotalGb <= 512) {
          marketingGb = 512.0;
        } else if (rawTotalGb <= 1024) {
          marketingGb = 1024.0;
        } else if (rawTotalGb <= 2048) {
          marketingGb = 2048.0;
        } else {
          marketingGb = rawTotalGb.roundToDouble();
        }

        final int marketingTotalBytes = (marketingGb * 1024 * 1024 * 1024).toInt();
        final int systemReservedBytes = marketingTotalBytes - rawTotal;
        final int adjustedUsedBytes = rawUsed + systemReservedBytes;

        _totalStorageBytes = marketingTotalBytes;
        _usedStorageBytes = adjustedUsedBytes;
        PreferencesService.saveCachedTotalStorage(marketingTotalBytes);
        PreferencesService.saveCachedUsedStorage(adjustedUsedBytes);
      } else {
        _totalStorageBytes = 0;
        _usedStorageBytes = 0;
      }

      // Query/calculate space for all volumes
      for (var vol in _storageVolumes) {
        if (vol.isInternal) {
          vol.totalBytes = _rawTotalStorageBytes;
          vol.usedBytes = _rawUsedStorageBytes;
        } else {
          final volSpace = await RootShizukuService.getStorageSpace(path: vol.path);
          if (volSpace != null) {
            vol.totalBytes = volSpace['totalBytes'] ?? 0;
            vol.usedBytes = volSpace['usedBytes'] ?? 0;
          }
        }
      }

      notifyListeners();
    }
  }

  void setRootPath(String path) {
    // Selecting a local root directory means dropping out of remote browsing mode and avoiding local paths being misdirected to a remote client
    // (Has led to the problem of "returning to root directory to display empty directory, restart only recovery".)
    if (_tabs.isNotEmpty) exitRemoteMode();
    _rootPath = path;
    if (_tabs.isNotEmpty) {
      activeTab.currentPath = path;
    }
    notifyListeners();
  }

  /// Fetch the current active pane homepage directory path; null means not set
  String? get homeDirectory {
    return _enableSplitScreen
        ? PreferencesService.getHomeDirectoryRight()
        : PreferencesService.getHomeDirectoryLeft();
  }

  /// Retrieve path for the prefix pane
  String? getHomeDirectoryForPane(int tabIndex) {
    return tabIndex == 0
        ? PreferencesService.getHomeDirectoryLeft()
        : PreferencesService.getHomeDirectoryRight();
  }

  /// Set the current active pane directory as the first page
  Future<void> setCurrentAsHome() async {
    final path = currentPath;
    if (_activeTabIndex == 0) {
      await PreferencesService.saveHomeDirectoryLeft(path);
    } else {
      await PreferencesService.saveHomeDirectoryRight(path);
    }
    notifyListeners();
  }

  /// Set the specified path to the current active pane front page
  /// Use parent directory if the file path is entered
  Future<void> setAsHomeDirectory(String path) async {
    String dirPath = path;
    try {
      if (File(path).existsSync()) {
        dirPath = p.dirname(path);
      }
    } catch (_) {}
    if (_activeTabIndex == 0) {
      await PreferencesService.saveHomeDirectoryLeft(dirPath);
    } else {
      await PreferencesService.saveHomeDirectoryRight(dirPath);
    }
    notifyListeners();
  }

  /// Cancel the current startup of pane's homepage settings
  Future<void> clearHomeDirectory() async {
    // Must pass null (delete key), save '' will be read back by getHomeDirectory* instead of null,
    // Disables the "not set" decision (goToHome et al.! = null judgement).
    if (_activeTabIndex == 0) {
      await PreferencesService.saveHomeDirectoryLeft(null);
    } else {
      await PreferencesService.saveHomeDirectoryRight(null);
    }
    notifyListeners();
  }

  /// Jump to the current active pane front page directory
  Future<void> goToHome() async {
    final home = homeDirectory;
    if (home != null) {
      await loadDirectory(home);
    }
  }

  /// Test all storage files (internal storage + SD card + U disk/OTG, supporting non-original file systems such as NTFS/exFAT).
  /// Optimization point:
  /// 1. Reflects path in API to extrapolate paths from id (e. g. XXXX-XXXX->/storage/XXXX-XXXX) when empty
  /// 2. Check isMounted status and add only mounted volumes
  /// 3. Continue to reverse the logical combination of detected volumes (repair of skipping U disk) even if a reflection is found
  /// 4. Enhance regression logic, enumerate /mnt/media_rw/ directory (part of ROM U board mount point)
  /// 5. Parsing /proc/mounts (most reliable means to detect U disks for non-original file systems such as NTFS/exFAT/ext4)
  /// 6. Embrace more common U disk mount paths (different ROM mount points, e. g. /mnt/usb_storage, /mnt/udisk etc.)
  Future<void> _detectStorageVolumes() async {
    debugPrint('[Z3nF113] _detectStorageVolumes: enter (isAndroid=${Platform.isAndroid})');
    final volumes = <StorageVolume>[];
    final seenPaths = <String>{};

    // EMUI e.g. ROM is an alias for internal storage, and listSync() will be listed directly
    // Normal subdirectories like Android/ images/.config. If it is started as a U board mount point,
    // Each subdirectorate is misreported as "USB Drive (xxx)" (2026-11-30 user live).
    // There's a unified interception of known internal storage aliases and their subpathies.
    const internalStorageAliases = <String>[
      '/storage/emulated/0',
      '/storage/emulated',
      '/mnt/sdcard',
      '/sdcard',
      '/storage/sdcard0',
      '/mnt/user/0/primary',
      '/data/media/0',
    ];

    bool isInternalStoragePath(String path) {
      final normalized = p.normalize(path);
      for (final alias in internalStorageAliases) {
        if (normalized == alias || normalized.startsWith('$alias/')) return true;
      }
      return false;
    }

    void addVolume(String name, String path, bool isInternal) {
      if (path.isEmpty || seenPaths.contains(path)) return;
      // All non-internal files are rejected if they fall under the internal storage path (prevent misreporting of a normal directory as U)
      if (!isInternal && isInternalStoragePath(path)) return;
      try {
        final dir = Directory(path);
        if (!dir.existsSync()) return;
      } catch (_) {
        return;
      }
      seenPaths.add(path);
      volumes.add(StorageVolume(name: name, path: path, isInternal: isInternal));
    }

    // ─ Phase I: Retrieving the storage file with StorageManager reflection
    try {
      final rawVolumes = await RootShizukuService.getStorageVolumes();
      if (rawVolumes.isNotEmpty) {
        for (final vol in rawVolumes) {
          final isMounted = vol['isMounted'] as bool? ?? true;
          if (!isMounted) continue;

          var path = vol['path'] as String?;
          final isEmulated = vol['isEmulated'] as bool? ?? false;
          final description = vol['description'] as String?;
          final id = vol['id'] as String?;

          // Repair: getDirectory() from U Disk/OTG in reflective API often returns null.
          // Inference of path from id (e. g. id=XXXX-XXXX->/storage/XXXX-XXXX)
          if ((path == null || path.isEmpty) && id != null && id.isNotEmpty) {
            if (id.contains('-') && id.length <= 9) {
              path = '/storage/$id';
            } else if (id == 'primary') {
              path = '/storage/emulated/0';
            }
          }

          // Rehabilitate: Internal storage files are forced to use /storage/emulated/0,
          // Avoid reflective API returns bottom path (e.g. /data/media/0) leading to duplication with regression logic
          if (isEmulated) {
            path = '/storage/emulated/0';
          }

          if (path == null || path.isEmpty) continue;

          String name;
          if (description != null && description.isNotEmpty) {
            name = description;
          } else if (path == '/storage/emulated/0') {
            name = 'Internal Storage';
          } else if (id != null && id.contains('-')) {
            name = 'USB Drive ($id)';
          } else {
            name = 'SD Card / USB';
          }

          addVolume(name, path, isEmulated);
        }
      }
    } catch (e) {
      debugPrint('[Z3nF113] _detectStorageVolumes reflection failed: $e');
    }

    // – Phase II: Rewinding logic (even if reflective API results continue, merging U disks and other skipped rolls) -
    if (Platform.isAndroid) {
      addVolume('Internal Storage', '/storage/emulated/0', true);

      // 2.1 Remote storage through getExternalStorageDirectories detection
      try {
        final extDirs = await getExternalStorageDirectories();
        if (extDirs != null) {
          for (final dir in extDirs) {
            final path = dir.path;
            if (path.contains('/Android/')) {
              final root = path.substring(0, path.indexOf('/Android/'));
              if (root != '/storage/emulated/0' && root != '/storage/emulated') {
                final baseName = p.basename(root);
                final name = baseName.contains('-') ? 'USB Drive ($baseName)' : 'SD Card / USB';
                addVolume(name, root, false);
              }
            }
          }
        }
      } catch (_) {}

      // 2.2 Embracing /storage directory (SD card and most of the U disks are mounted here)
      try {
        final storageDir = Directory('/storage');
        if (storageDir.existsSync()) {
          final list = storageDir.listSync();
          for (final entity in list) {
            if (entity is Directory) {
              final base = p.basename(entity.path);
              if (base != 'emulated' && base != 'self' && base != 'enterprise' && base != 'runtime') {
                final name = base.contains('-') ? 'USB Drive ($base)' : 'SD Card / USB ($base)';
                addVolume(name, entity.path, false);
              }
            }
          }
        }
      } catch (_) {}

      // 2.3 Embracing /mnt/media_rw Directory (U Disk/SD Card Mounting Point for Part ROM)
      // Add only directory containing - (SD card/U disk typical format XXXX-XXXX), exclude system directory
      try {
        final mediaRwDir = Directory('/mnt/media_rw');
        if (mediaRwDir.existsSync()) {
          final list = mediaRwDir.listSync();
          for (final entity in list) {
            if (entity is Directory) {
              final base = p.basename(entity.path);
              // The directory name of the SD card/U disk is usually in XXXX-XXXX format (including hyphenation)
              if (base.contains('-') && base.length <= 9) {
                final storagePath = '/storage/$base';
                final name = 'USB Drive ($base)';
                if (Directory(storagePath).existsSync()) {
                  addVolume(name, storagePath, false);
                } else {
                  addVolume(name, entity.path, false);
                }
              }
            }
          }
        }
      } catch (_) {}

      // 2.4 Parsing /proc/mounts (most reliable means to detect U disks for non-original file systems such as NTFS/exFAT)
      // /proc/mounts format: device mount_point filesystem_type options dump pass
      try {
        final mountsFile = File('/proc/mounts');
        if (mountsFile.existsSync()) {
          final lines = mountsFile.readAsLinesSync();
          // Removable storage common file system type
          const removableFsTypes = {
            'vfat', 'fat', 'fat32', 'ntfs', 'exfat', 'ext4', 'ext3', 'ext2',
            'f2fs', 'fuseblk', 'fuse.ntfs', 'fuse.exfat', 'sdcardfs', 'esdfs',
          };
          // Moveable storage of common mount point prefix
          const removablePrefixes = [
            '/storage/', '/mnt/media_rw/', '/mnt/usb', '/mnt/udisk',
            '/mnt/usb_storage', '/mnt/usbhost', '/storage/usbdisk',
            '/storage/usb', '/mnt/sdcard', '/mnt/extSdCard',
          ];
          // Internal storage mount point (exclusion)
          const internalMounts = {
            '/storage/emulated', '/storage/emulated/0', '/storage/self',
            '/mnt/runtime', '/mnt/user', '/data', '/system', '/vendor',
            '/product', '/metadata', '/misc', '/cache', '/dev', '/proc',
            '/sys', '/apex', '/linkerconfig', '/odm', '/oem', '/persist',
          };

          for (final line in lines) {
            final parts = line.split(RegExp(r'\s+'));
            if (parts.length < 3) continue;
            final mountPoint = parts[1];
            final fsType = parts[2];

            // Skip Internal Storage and System Mounting Point
            if (internalMounts.any((m) => mountPoint == m || mountPoint.startsWith('$m/'))) continue;
            // Only focus on removable mounted point prefix
            if (!removablePrefixes.any((p) => mountPoint.startsWith(p))) continue;
            // Focus only on common mobile storage file systems
            if (!removableFsTypes.contains(fsType)) continue;
            // Skip Subdirectories under /storage/emulated
            if (mountPoint.startsWith('/storage/emulated/')) continue;

            final baseName = p.basename(mountPoint);
            if (baseName.isEmpty || baseName == 'emulated' || baseName == 'self') continue;

            String name;
            if (fsType == 'ntfs' || fsType == 'fuse.ntfs' || fsType == 'fuseblk') {
              name = 'USB Drive (NTFS)';
            } else if (fsType == 'exfat' || fsType == 'fuse.exfat') {
              name = 'USB Drive (exFAT)';
            } else if (baseName.contains('-')) {
              name = 'USB Drive ($baseName)';
            } else {
              name = 'USB Drive / SD Card';
            }

            addVolume(name, mountPoint, false);
          }
        }
      } catch (e) {
        debugPrint('[Z3nF113] _detectStorageVolumes /proc/mounts parse failed: $e');
      }

      // 2.5 Embrace more common U disk mount path (different ROM mount points)
      // Note: '/mnt/sdcard' is an internal storage alias (Fly EMUI with direct listSync out)
      // Android / images/ . config subdirectories must not be listed here; otherwise 2.5
      // The subdirectories are expanded by mislabelling all of them as "USB Drive(xx). Internal storage is added separately from the front.
      const extraMountPaths = [
        '/mnt/usb_storage', '/mnt/udisk', '/mnt/usb0', '/mnt/usb1',
        '/mnt/usbhost', '/storage/usbdisk', '/storage/usb0', '/storage/usb1',
        '/mnt/extSdCard', '/mnt/extern_sd', '/mnt/usb_storage/USB_DISK0',
      ];
      for (final path in extraMountPaths) {
        try {
          final dir = Directory(path);
          if (dir.existsSync()) {
            // Check if there is a subdirectories (part of ROM will recreate the subdirectory under U mount point)
            final subDirs = dir.listSync().whereType<Directory>().toList();
            if (subDirs.isNotEmpty) {
              for (final subDir in subDirs) {
                final subBase = p.basename(subDir.path);
                if (subBase != 'emulated' && subBase != 'self' && subBase.isNotEmpty) {
                  addVolume('USB Drive ($subBase)', subDir.path, false);
                }
              }
            } else {
              final baseName = p.basename(path);
              addVolume('USB Drive / SD Card ($baseName)', path, false);
            }
          }
        } catch (_) {}
      }
    } else {
      // Windows: An enumerator (A/B is a historical soft drive reservation, sweeping from C to Z),
      // Show all local disks / U drives / moving hard disks in the list of first page scrolls on desktop end.
      if (Platform.isWindows) {
        for (var code = 0x43; code <= 0x5A; code++) {
          final letter = String.fromCharCode(code);
          try {
            final drive = Directory('$letter:\\');
            if (!drive.existsSync()) continue;
            addVolume('Local Disk ($letter:)', '$letter:\\', code == 0x43);
          } catch (_) {
            // No permissions or device not ready (e. g. empty light drive)-> Skip this disk
          }
        }
      }
      final dir = await getApplicationDocumentsDirectory();
      addVolume('Documents', dir.path, true);
    }

    _storageVolumes = volumes;
    await updateStorageSpace();
    debugPrint('[Z3nF113] _detectStorageVolumes: found ${volumes.length} volumes: ${volumes.map((v) => "${v.name}(${v.path})").join(", ")}');
  }

  /// Open method: retesting the memory (used for U Disk/SD refreshed after heat plug-in)
  Future<void> refreshStorageVolumes() async {
    await _detectStorageVolumes();
    notifyListeners();
  }

  /// Lists all available Windows (virtual data source for this computer view).
  /// A/B is a history soft drive saver, sweeped from C to Z; no permissions or equipment not ready (air-drive etc.)
  /// Disk skips. The entry is a real [Directory] entity (an icon/type judgement can be reused),
  /// Path is standard board root (e. g. `C:\`), click into normal local browsing.
  Future<List<FileItemModel>> _listWindowsDrives() async {
    final drives = <FileItemModel>[];
    for (var code = 0x43; code <= 0x5A; code++) {
      final letter = String.fromCharCode(code);
      final root = '$letter:\\';
      try {
        final dir = Directory(root);
        if (!dir.existsSync()) continue;
        final stat = dir.statSync();
        drives.add(FileItemModel(
          entity: dir,
          name: 'Local Disk ($letter:)',
          path: root,
          isDirectory: true,
          size: 0,
          modified: stat.modified,
        ));
      } catch (_) {
        // No permissions or device not ready - > Skip this tray
      }
    }
    return drives;
  }

  /// Storage Volume Change Event Channel (U Disk/SD carat plug-in)
  static const MethodChannel _storageChannel = MethodChannel('com.n1g31.z3nf113/storage');
  bool _storageListenerRegistered = false;

  /// Register storage roll heat plug-in for listening
  void _registerStorageListener() {
    if (_storageListenerRegistered || !Platform.isAndroid) return;
    _storageListenerRegistered = true;
    _storageChannel.setMethodCallHandler((call) async {
      if (call.method == 'onStorageVolumesChanged') {
        debugPrint('[Z3nF113] Storage volumes changed, refreshing...');
        await refreshStorageVolumes();
      }
    });
  }

  Future<void> init() async {
    debugPrint('[Z3nF113] FileManagerProvider.init: enter');
    // Registering storage roll heat plug-in listening (U Disk/SD card insertion/extraction autonew)
    _registerStorageListener();

    // Clearing the application of permissions may not be consistent: if "All file management" is missing,
    // Proactive request (consistent with initial installation) to avoid subsequent loadDirectory failure due to lack of access.
    if (Platform.isAndroid) {
      try {
        if (!await Permission.manageExternalStorage.isGranted) {
          final status = await Permission.manageExternalStorage.request();
          if (!status.isGranted) {
            debugPrint('[Z3nF113] init: storage permission not granted; directory loading may be limited');
          }
        }
      } catch (e) {
        debugPrint('[Z3nF113] init: failed to request storage permission: $e');
      }
    }

    String initialPath = '/';
    if (Platform.isAndroid) {
      initialPath = '/storage/emulated/0';
      if (!Directory(initialPath).existsSync()) {
        final dir = await getExternalStorageDirectory();
        initialPath = dir?.path ?? '/';
      }
      _rootPath = initialPath;
    } else if (Platform.isWindows) {
      // Windows: Browse the page root = virtual "this computer" (Sentry '/'), open and list all disks,
      // Points into real path browsing -- same as resource manager. '/' must not fall
      // Directory('/'). list(): It lists the roots of the current work drive and gives a false path to '/ xx'.
      // The real list is provided by the Windows root branch of _listWindowsDrives.
      initialPath = '/';
      _rootPath = initialPath;
    } else {
      final dir = await getApplicationDocumentsDirectory();
      debugPrint('[Z3nF113] init: non-Android initialPath=${dir.path}');
      initialPath = dir.path;
      _rootPath = initialPath;
    }

    try {
    var homeLeft = PreferencesService.getHomeDirectoryLeft();
    var homeRight = PreferencesService.getHomeDirectoryRight();

    // Windows One-time migration: the default initial path for old construction is "file directory", sustainable label/
    // It may be stored in the home directory preferences (or is contaminated by POSIX assuming '/D:\...' form).
    // Only "old version default" will be migrated, and all other paths that the user has voluntarily browsed will remain intact.
    // The first time you open a page after an upgrade, you see the virtual "this computer."
    String? legacyWindowsDocs;
    if (Platform.isWindows) {
      try {
        legacyWindowsDocs = (await getApplicationDocumentsDirectory()).path;
      } catch (_) {}
    }
    String migrateWindowsLegacyPath(String path) {
      final docs = legacyWindowsDocs;
      if (docs == null || docs.isEmpty) return path;
      if (path == docs || path == '/$docs') return '/';
      return path;
    }
    if (homeLeft != null) homeLeft = migrateWindowsLegacyPath(homeLeft);
    if (homeRight != null) homeRight = migrateWindowsLegacyPath(homeRight);

    final savedTabsData = PreferencesService.getSavedTabs();
    if (savedTabsData.isNotEmpty) {
      final allTabs = savedTabsData.map((data) {
        final hist = (data['pathHistory'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .where((e) => e.isNotEmpty)
                .toList() ??
            <String>[];
        final rawIdx = data['historyIndex'];
        final idx = rawIdx is int ? rawIdx : -1;
        final maxIdx = hist.isEmpty ? -1 : hist.length - 1;
        return FolderTab(
          id: data['id']?.toString() ?? DateTime.now().millisecondsSinceEpoch.toString(),
          currentPath: data['currentPath']?.toString() ?? initialPath,
          isPinned: data['isPinned'] ?? false,
          pathHistory: hist,
          historyIndex: idx.clamp(-1, maxIdx).toInt(),
        );
      }).toList();

      if (_rememberLastFolder) {
        _tabs = allTabs;
      } else {
        _tabs = allTabs.where((t) => t.isPinned).toList();
      }
      // The Windows migration also works on the restored tab path.
      for (final t in _tabs) {
        t.currentPath = migrateWindowsLegacyPath(t.currentPath);
        for (int i = 0; i < t.pathHistory.length; i++) {
          t.pathHistory[i] = migrateWindowsLegacyPath(t.pathHistory[i]);
        }
      }

      if (_tabs.isEmpty) {
        _tabs = [
          FolderTab(
            id: DateTime.now().millisecondsSinceEpoch.toString(),
            currentPath: initialPath,
          )
        ];
      }

      if (homeLeft != null && homeLeft.isNotEmpty) {
        if (_tabs.isNotEmpty) {
          _tabs[0] = FolderTab(
            id: _tabs[0].id,
            currentPath: homeLeft,
            isPinned: _tabs[0].isPinned,
          );
        } else {
          _tabs = [FolderTab(id: DateTime.now().millisecondsSinceEpoch.toString(), currentPath: homeLeft)];
        }
      }

      if (_enableSplitScreen) {
        if (_tabs.length < 2) {
          final rightPath = (homeRight != null && homeRight.isNotEmpty) ? homeRight : initialPath;
          _tabs.add(FolderTab(
            id: (DateTime.now().millisecondsSinceEpoch + _tabs.length).toString(),
            currentPath: rightPath,
          ));
        } else if (homeRight != null && homeRight.isNotEmpty) {
          _tabs[1] = FolderTab(
            id: _tabs[1].id,
            currentPath: homeRight,
            isPinned: _tabs[1].isPinned,
          );
        }
      }
      _activeTabIndex = 0;
    } else {
      final leftPath = (homeLeft != null && homeLeft.isNotEmpty) ? homeLeft : initialPath;
      _tabs = [
        FolderTab(
          id: DateTime.now().millisecondsSinceEpoch.toString(),
          currentPath: leftPath,
        )
      ];
      if (_enableSplitScreen) {
        final rightPath = (homeRight != null && homeRight.isNotEmpty) ? homeRight : initialPath;
        _tabs.add(FolderTab(
          id: (DateTime.now().millisecondsSinceEpoch + 1).toString(),
          currentPath: rightPath,
        ));
      }
      _activeTabIndex = 0;
    }

    // Reset pane map after the tab is restored to ensure that each and every one of the existing tabs is pointed at the right and left under the two windows
    _activePaneIndex = 0;
    _paneTabIndexes[0] = 0;
    _paneTabIndexes[1] = _tabs.length > 1 ? 1 : 0;

    await _detectStorageVolumes();
    final path0 = _tabs.isNotEmpty ? _tabs[0].currentPath : (homeLeft ?? initialPath);
    // Clearing the application's permission status may be inconsistent (system shows authorized but actually rejected).
    // Direct loadDirectory causes flashbacks due to an anomaly. Protect here: load failures are recorded only, do not collapse.
    try {
      await loadDirectory(path0, showLoading: false);
    } catch (e) {
      debugPrint('[Z3nF113] init loadDirectory failed (path=$path0): $e');
    }
    if (_enableSplitScreen) {
      final path1 = _tabs.length > 1 ? _tabs[1].currentPath : (homeRight ?? initialPath);
      try {
        await loadDirectoryForTab(1, path1, showLoading: false);
      } catch (e) {
        debugPrint('[Z3nF113] init loadDirectoryForTab failed (path=$path1): $e');
      }
    }
    } catch (e) {
      // Different types of preferences/storage may be inconsistent after the application has been cleared, and any anomalies will never allow the start-up to retreat:
      // Degradation to a single local tab with loadDirectory 's successive protection guarantees available.
      debugPrint('[Z3nF113] init: failed to restore tab; using default local tab: $e');
      _tabs = [FolderTab(id: DateTime.now().millisecondsSinceEpoch.toString(), currentPath: initialPath)];
      _activeTabIndex = 0;
      _activePaneIndex = 0;
      _paneTabIndexes[0] = 0;
      _paneTabIndexes[1] = 0;
    }
    debugPrint('[Z3nF113] FileManagerProvider.init: done (tabs=${_tabs.length}, volumes=${_storageVolumes.length})');
  }

  bool isRestrictedPath(String path) {
    // Decoupling the "circumstance" mark (zero-wide character / '/.' component) before determining.
    // The variable path is invisible on the interface (zero-wide characters do not rewrite), and a direct substring match will miss out.
    // (`/Android/` + ZWSP > `data` Disconnects '/android/data' back to false),
    // Restricted path is given as a normal path to Dart IO, stat of the app process was rejected by FUSE
    // Throw `PathAccessException: Exists failed (errno 13)`.
    path = stripRestrictedVariantMarkers(path);
    // Collapse double slashes to prevent bypasses, e.g. //data -> /data
    String normalized = path.replaceAll(RegExp(r'/+'), '/');
    if (path.startsWith('/') && !normalized.startsWith('/')) {
      normalized = '/$normalized';
    }

    // Normalize /sdcard and /mnt/sdcard to /storage/emulated/0
    if (normalized.startsWith('/sdcard')) {
      normalized = normalized.replaceFirst('/sdcard', '/storage/emulated/0');
    } else if (normalized.startsWith('/mnt/sdcard')) {
      normalized = normalized.replaceFirst('/mnt/sdcard', '/storage/emulated/0');
    }

    // App's own private directories are always readable/writable by the app itself.
    // Do not treat them as restricted: using shell `cp` on /data/user/0/<pkg>/cache
    // fails on Android 10+ because the shell process lacks permission to read the
    // app's private data. Dart IO can read these files directly.
    // applicationId (currently com.n1g31.z3nf113) must match android/app/build.gradle.kts.
    const packageName = 'com.n1g31.z3nf113';
    final ownPrivateRoots = [
      '/data/data/$packageName',
      '/data/user/0/$packageName',
    ];
    for (final root in ownPrivateRoots) {
      if (normalized == root || normalized.startsWith('$root/')) {
        return false;
      }
    }

    final lower = normalized.toLowerCase();
    if (lower.contains('/android/data') || lower.contains('/android/obb')) {
      return true;
    }
    // Only /data (excluding /data/media and app's own private tree) is strictly restricted by default
    if (normalized == '/data' || (normalized.startsWith('/data/') && !normalized.startsWith('/data/media'))) {
      return true;
    }
    return false;
  }

  /// Delete restricted path (other applications Android/{data, obb}) entry.
  ///
  /// Channels tried in turn:
  /// 1 shell `rm -rf`(root / Shizuku) - the most complete and independent of a direct visit;
  /// 2 Standard Path Dart IO ** Directly deleted** - ** Do not do any stat prefix **. Part ROM
  /// stat (`Exists failed`) is released unlink/opendir, standard for this type of device
  /// Path is available; first File and then Directory (the former will fail with EISDIR in the directory).
  /// Will not be deleted;
  ///3 Zero-wide variant path Dart IO removes the only available channel under "no direct access" mode:
  /// Variant path is folded back to the real path by kernel case-old, bypassing FUSE.
  /// All failed ** drop error** (silent return) with top alert to user.
  Future<void> _deleteRestrictedItem(String path) async {
    try {
      await RootShizukuService.deleteItem(path, useRoot: useRootMode);
      return;
    } catch (e) {
      debugPrint('[Z3nF113] Restricted-path shell delete failed; trying direct standard-path delete: $e');
    }
    try {
      await File(path).delete();
      return;
    } catch (e) {
      debugPrint('[Z3nF113] Restricted-path standard File.delete failed: $e');
    }
    try {
      await Directory(path).delete(recursive: true);
      return;
    } catch (e) {
      debugPrint('[Z3nF113] Restricted-path standard Directory.delete failed; trying variant channel: $e');
    }
    if (await tryDeleteViaRestrictedVariants(path)) return;
    throw Exception('Delete failed (restricted path): $path');
  }

  /// Sub-items for list of restricted directories (other applications Android/{data, obb}) for global search etc.
  /// The "read-only" link is used (without changing any tab status).
  ///
  /// Channels are consistent with [loadDirectory] 's multilevel policy:
  /// 1 shell(root / Shizuku) - the most full rights;
  /// 2 Standard Path Dart IO - Part of ROM only stops stat but lets opendir;
  /// 3 '/./ 'Variant Paths - vivo, etc. ROM interdicted by path string;
  /// 4 Zero-wide character variant path - "No direct access required" channel;
  ///5 Kotlin Java PhH2PH API Bottom Path (/data/media/0).
  /// All unusable returns empty list (caller processed by empty directory).
  /// - Return entry path has been normalized back to standard path and can be used directly for follow-up on/operations.
  Future<List<FileItemModel>> listRestrictedChildItems(
    String dirPath, {
    bool? showHidden,
  }) async {
    final hidden = showHidden ?? _showHiddenFiles;
    // ① shell
    try {
      final status = await RootShizukuService.checkStatus();
      final rootOk = status.isRootAvailable;
      final shizukuOk = status.isShizukuAvailable && status.shizukuPermissionGranted;
      if (rootOk || shizukuOk) {
        final items = await RootShizukuService.listFiles(
          dirPath,
          useRoot: rootOk,
          showHiddenFiles: hidden,
        );
        if (items.isNotEmpty) return items;
      }
    } catch (e) {
      debugPrint('[Z3nF113] Failed to enumerate restricted directory via shell: $e');
    }
    // 2 Standard Path
    final std = await _listViaDartIo(dirPath, hidden);
    if (std != null) return std;
    // 3 '/./ 'Variant
    final dotVariant = _androidDotVariantPath(dirPath);
    if (dotVariant != null) {
      final items = await _listViaDartIo(dotVariant, hidden);
      if (items != null) {
        return items
            .map((it) => FileItemModel.fromCustom(
                  path: it.path.replaceAll('/Android/./', '/Android/'),
                  isDirectory: it.isDirectory,
                  size: it.size,
                  modified: it.modified,
                ))
            .toList();
      }
    }
    // 4 Zero-wide character variant
    for (final variant in androidRestrictedVariants(dirPath)) {
      final items = await _listViaDartIo(variant, hidden);
      if (items == null) continue;
      return items
          .map((it) => FileItemModel.fromCustom(
                path: normalizeVariantChildPath(it.path, variant, dirPath),
                isDirectory: it.isDirectory,
                size: it.size,
                modified: it.modified,
              ))
          .toList();
    }
    // 5 Bottom Path
    try {
      final raw = await RootShizukuService.listRawPath(dirPath, showHiddenFiles: hidden);
      if (raw != null) return raw;
    } catch (e) {
      debugPrint('[Z3nF113] Failed to enumerate restricted directory underlying paths: $e');
    }
    return const [];
  }

  /// Use the Dart IO directory and convert it into an entry; returns null to indicate that the channel is not available**,
  /// Return empty list to indicate that ** directory is indeed empty** (the two semantics must be distinguished, otherwise the empty directory will be
  /// I mistook it for "no reading" and went back to the weaker passages.
  /// Restricted entry stat will fail (FUSE refused), when size/modified degraded to default,
  /// does not affect search and return by name.
  Future<List<FileItemModel>?> _listViaDartIo(String target, bool showHidden) async {
    try {
      final entities = await Directory(target).list(followLinks: false).toList();
      final items = <FileItemModel>[];
      for (final e in entities) {
        final name = p.basename(e.path);
        if (!showHidden && name.startsWith('.')) continue;
        final isDir = e is Directory;
        var size = 0;
        var modified = DateTime.fromMillisecondsSinceEpoch(0);
        try {
          final st = await e.stat();
          size = st.size;
          modified = st.modified;
        } catch (_) {
          // No metadata can be found for restricted entries: keep the default value and do not block passage
        }
        items.add(FileItemModel.fromCustom(
          path: e.path,
          isDirectory: isDir,
          size: size,
          modified: modified,
        ));
      }
      return items;
    } catch (e) {
      return null;
    }
  }

  Future<void> enableRootMode() async {
    activeTab.useRootMode = true;
    activeTab.useShizukuMode = false;
    activeTab.needsPermission = false;
    notifyListeners();
    await loadDirectory(currentPath, showLoading: true);
  }

  Future<void> enableShizukuMode() async {
    final granted = await RootShizukuService.requestShizukuPermission();
    if (granted) {
      activeTab.useShizukuMode = true;
      activeTab.useRootMode = false;
      activeTab.needsPermission = false;
      notifyListeners();
      await loadDirectory(currentPath, showLoading: true);
    }
  }

  // - ─ Remote session self-repair (2026-09-20) -- -- -- — — -- -- _ -- __ -- – — was -- ─ was -- was -- -- was-- was -- - was it?
  //
  // Background: Apply to backstage, network switch or server empty recovery, bottom block/ native session
  // Actually dead, but Dart side only holds its own "connected" mark-> next time
  // The operation has to fail and only exits the connection re-introduction.
  // This fills all user-initiated remote operations with self-repair: recognition of connection type errors -> re-establish client
  // - > Try again... the determination and retesting process is pumped into remote_session_recovery.dart.

  /// The last time each connection is automatically rebuilt for re-cooling
  /// (server really doesn't get there, avoids each operation waiting to shake hands for nothing)
  final Map<String, DateTime> _remoteReconnectAt = {};
  static const Duration _remoteReconnectCooldown = Duration(seconds: 3);

  /// Rebuild a remote client for a tab (call when the original session is disabled).
  ///
  /// - hit cooling window - > returns false (caller throws the original error to avoid a chain of reconnection);
  /// - Success - > New client connected and replaced `tab.remoteClient`, returns true;
  /// - cryptremote not handled here: Sessions are managed by `CryptStreamServer` (with your own
  /// "Deposit cache client back-trying" logic, where it'll be reconnected.
  Future<bool> _rebuildRemoteClient(FolderTab tab) async {
    if (tab.isCryptRemote) return false;
    final conn = tab.remoteConnection;
    if (conn == null) return false;
    final now = DateTime.now();
    final last = _remoteReconnectAt[conn.id];
    if (last != null && now.difference(last) < _remoteReconnectCooldown) {
      debugPrint('[Z3nF113] Remote reconnect cooling down; skipping rebuild: ${conn.name}');
      WebdavDebugLog.log('[smb] rebuild SKIP (cooldown ${now.difference(last).inMilliseconds}ms) conn=${conn.name}');
      return false;
    }
    _remoteReconnectAt[conn.id] = now;
    final old = tab.remoteClient;
    WebdavDebugLog.log('[smb] rebuild START conn=${conn.name} host=${conn.host}');
    try {
      final fresh = NetworkConnectionsService.buildRemoteClient(conn);
      await fresh.connect();
      tab.remoteClient = fresh;
      if (old != null) {
        // Old client face-to-face disconnection to avoid original sessions holding on to socket leaks.
        unawaited(old.disconnect().catchError((_) {}));
      }
      debugPrint(
        '[Z3nF113] Remote connection rebuilt automatically: ${conn.name}(${conn.id}) path=${tab.currentPath}',
      );
      WebdavDebugLog.log('[smb] rebuild OK conn=${conn.name}');
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('[Z3nF113] Remote connection auto-rebuild failed: ${conn.name} → $e');
      WebdavDebugLog.log('[smb] rebuild FAIL conn=${conn.name} err=$e');
      return false;
    }
  }

  /// Execute a remote operation; automatically re-establish connection and try again in case of an error in the "connecting failed" class.
  ///
  /// All user-initiated remote writing (delete/rename/new folder/new file) should go
  /// Here: It turns "The first failure to cut backstage" into transparency for users.
  Future<T> _withRemoteRetry<T>(
    FolderTab tab,
    Future<T> Function(RemoteClient client) operation, {
    required String tag,
  }) async {
    final initial = tab.remoteClient;
    if (initial == null) {
      throw StateError('Remote client not ready: $tag');
    }
    return retryWithRemoteReconnect<T>(
      // Retry must use a client ** after reconstruction (tab.remoteClient has been replaced).
      attempt: () => operation(tab.remoteClient ?? initial),
      reconnect: () => _rebuildRemoteClient(tab),
      onError: (e, willRetry) {
        debugPrint(
          '[Z3nF113] Remote operation failed ($tag): $e${willRetry ? ' → reconnected, retrying once' : ''}',
        );
      },
    );
  }

  /// Apply remote session medical check-up back to the front desk: active tab connections are recreated silently if disabled.
  ///
  /// Called by `didChangeAppLifecycleState(resumed)` in direct-and-forget
  /// (internal 8s overtime, not blocking UI). So the user returns to the first operation after application without crashing into a wall.
  Future<void> checkActiveRemoteSession() async {
    final tab = activeTab;
    if (!tab.isRemote || tab.isCryptRemote) return;
    final client = tab.remoteClient;
    if (client == null) return;
    bool alive;
    try {
      alive = await client.checkAlive().timeout(const Duration(seconds: 8));
    } catch (e) {
      WebdavDebugLog.log('[smb] resume checkAlive threw: $e');
      alive = false;
    }
    WebdavDebugLog.log('[smb] resume checkAlive result=$alive conn=${tab.remoteConnection?.name}');
    if (alive) return;
    debugPrint(
      '[Z3nF113] Foreground check: remote session expired; rebuilding connection ${tab.remoteConnection?.name}',
    );
    final ok = await _rebuildRemoteClient(tab);
    if (ok) {
      // Recreated list of directories may be expired and updated silently (without interruption to user).
      unawaited(loadDirectory(tab.currentPath, showLoading: false, clearCache: true));
    }
  }

  /// Quits the remote viewing mode currently active tab, repositioned for local browsing.
  /// When explicitly selecting a local archive/ root directory, avoids the local path being misdirected to a remote client,
  /// results in loadDirectory entering the remote branch to return empty list (i. e. "Return to root directory display empty directory question).
  void exitRemoteMode() {
    final tab = activeTab;
    if (!tab.isRemote) return;
    try {
      tab.remoteClient?.disconnect();
    } catch (_) {}
    tab.remoteClient = null;
    tab.remoteConnection = null;
    tab.isRemote = false;
    notifyListeners();
  }

  /// Determines whether the given path is a local archive (rather than a remote one).
  /// Use to automatically exit the remote mode when Navigating to a local path in a remote tab.
  bool _isPathOnLocalStorage(String path) {
    final normalized = path.replaceAll(RegExp(r'/+'), '/');
    if (normalized == '/storage/emulated/0' || normalized.startsWith('/storage/emulated/0/')) return true;
    for (final volume in _storageVolumes) {
      final volPath = volume.path.replaceAll(RegExp(r'/+'), '/');
      if (normalized == volPath || normalized.startsWith('$volPath/')) return true;
    }
    return false;
  }

  // - ─ archive browsing (zip://virtual path, read-only)— -- -- --— --- -- ---- --- — -- — — - —
  //
  // The compressor is no longer skipping a separate view page, but currently browsing into the tab as a subdirector:
  // Virtual path `zip://{zipAbsolutePath}|{internalDir}` from FolderTab
  // currentPath/currentFiles/pathHistory, browsing/returning/advance is no different from the normal directory.

  /// Parsed LRU cache (key = zip absolute path, capacity 3).
  ///
  /// Cache is [ArchiveIndex] pure data, **not a **package:archive Archive object diagram:
  /// Once a complete Archive return is achieved, the main thread deep copying large object maps will continuously expand the stacks.
  ///CPU, which is the root of Input opening out.
  /// Now parsing and directory folding are done in the area of separation, subdirectorate navigation on all levels
  /// [ArchiveIndex.children] O(1) hit, no repackaging and no full-screen scan.
  /// Map Inserted: Deleted and inserted at the same price when hit LRU touch, overcapacity phase-out is oldest (first key).
  final Map<String, ArchiveIndex> _zipArchiveCache = {};
  static const int _zipArchiveCacheCapacity = 3;

  /// Fetch (and cache) archive index; zip does not exist / empty / parsing failed to return null.
  Future<ArchiveIndex?> _getZipArchiveCached(String zipPath) async {
    if (_zipArchiveCache.containsKey(zipPath)) {
      final hit = _zipArchiveCache.remove(zipPath)!;
      _zipArchiveCache[zipPath] = hit; // Touch: Move to the latest
      return hit;
    }
    try {
      final f = File(zipPath);
      if (!f.existsSync() || f.lengthSync() == 0) return null;
      final index = await ArchiveService.readArchiveIndex(zipPath);
      _zipArchiveCache.remove(zipPath);
      _zipArchiveCache[zipPath] = index;
      while (_zipArchiveCache.length > _zipArchiveCacheCapacity) {
        _zipArchiveCache.remove(_zipArchiveCache.keys.first);
      }
      return index;
    } catch (e) {
      debugPrint('[Z3nF113] Failed to parse archive: $zipPath, $e');
      return null;
    }
  }

  /// Encryption pre-check: direct re-use of sequestered signs for index caches to avoid synchronisation in the main thread
  /// Run a ZipDecoder.decodeBuffer.
  bool _zipPasswordRequired(String zipPath) {
    final cached = _zipArchiveCache[zipPath];
    if (cached != null) return cached.hasEncryptedEntries;
    return ArchiveService.zipNeedsPassword(zipPath);
  }

  /// Construct browsing list items from archive entries.
  ///
  /// path using zp:// virtual path (directories ending with `/`), the level of access is just not related to real IO
  /// Placeholder stub (in icons/ models) name and displayPath; changing time entry lastModTime,
  /// When this information is not available (e.g. folding directory) now.
  FileItemModel _zipEntryToFileItem({
    required String zipPath,
    required String fullInternalPath,
    required String name,
    required bool isDirectory,
    required int size,
    int? lastModTime,
  }) {
    return FileItemModel(
      entity: isDirectory ? Directory('zip://$zipPath|$fullInternalPath') : File('zip://$zipPath|$fullInternalPath'),
      name: name,
      // - cataloging with buildZipVirtualPath (fix slash, writing the link to identify the directory tree by slash);
      // The file must be spelld as it is ** without a slash - buildZipVirtualPath ends with any non-`/`
      // internalDir supplement `/`, with a tail slash on the file path (delete/repress/ paste/)
      // `path.endsWith('/')` mischaracterizes files to a directory: unpressure/paint collection subtree as
      // A silent failure to rename output `newName/` directory entry.
      path: isDirectory
          ? FileUtils.buildZipVirtualPath(zipPath, fullInternalPath)
          : 'zip://$zipPath|$fullInternalPath',
      isDirectory: isDirectory,
      size: size,
      modified: (lastModTime != null && lastModTime > 0)
          ? DateTime.fromMillisecondsSinceEpoch(lastModTime * 1000)
          : DateTime.now(),
    );
  }

  /// Generate a list of entries in zip by the current internalDir.
  ///
  /// Directory Collapse / Deweight / Natural Sorting has been completed when [ArchiveIndex] is constructed in the quarantine area, here only press
  /// [ArchiveIndex.childrenOf] takes direct sub-items from the current directory and applies the "Show hidden files" switch,
  /// Complexity O (number of current directory items) no longer increases with the number of whole package entries.
  /// Hide file filter is consistent with local directory branch (controlled by the "Show hidden file" switch).
  List<FileItemModel> _buildZipEntries(
      ArchiveIndex index, String zipPath, String internalDir) {
    final items = <FileItemModel>[];
    for (final item in index.childrenOf(internalDir)) {
      if (!_showHiddenFiles && item.name.startsWith('.')) continue;
      items.add(_zipEntryToFileItem(
        zipPath: zipPath,
        fullInternalPath: item.fullPath,
        name: item.name,
        isDirectory: item.isDirectory,
        size: item.size,
        lastModTime: item.lastModTime,
      ));
    }
    return items;
  }

  /// zip:// process light hints (SnackBar in provider without BuildContext)
  /// Same as the hint channel for remote branch)
  void _showZipToast(String message) {
    final ctx = _gateContext(null);
    if (ctx != null && ctx.mounted) {
      ScaffoldMessenger.of(ctx).showSnackBar(
        SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
      );
    }
  }

  ///v1 Encrypted Compressor Package Hint: Enter passwords in the browse page is not supported for the time being and re-use "Please enter a password" text.
  /// (Independent view page ArchiveViewerScreen still has a full password process, browsing page v1 not done.)
  void _showZipPasswordRequiredToast() {
    try {
      final ctx = _gateContext(null);
      if (ctx != null && ctx.mounted) {
        _showZipToast(L10n.of(ctx).crypt_error_password_required);
      }
    } catch (_) {}
  }

  /// zip does not open (file deleted/empty/damaged), re-use "unopenable: cause" text.
  void _showZipOpenFailedToast(String zipPath) {
    try {
      final ctx = _gateContext(null);
      if (ctx != null && ctx.mounted) {
        _showZipToast(L10n.of(ctx).archive_open_failed_with_reason(zipPath));
      }
    } catch (_) {}
  }

  /// zip://loading failed (need password/file non-existent/ parsing failed) returns to the real parent directory where Zip is.
  ///
  /// The zip:// path that just pushed into the history store will be replaced ** with a parent directory instead of another one:
  /// Otherwise the user returns to unopenable zip-> failed to retreat again to develop a circular experience.
  Future<void> _fallbackZipToParent(FolderTab tab, String zipPath, {bool showLoading = true, bool recordHistory = true}) async {
    final parent = p.dirname(zipPath);
    if (recordHistory &&
        tab.pathHistory.isNotEmpty &&
        tab.historyIndex >= 0 &&
        tab.historyIndex < tab.pathHistory.length &&
        tab.pathHistory[tab.historyIndex].startsWith('zip://')) {
      tab.pathHistory[tab.historyIndex] = parent;
    }
    tab.isLoading = false;
    await loadDirectory(parent, showLoading: showLoading);
  }

  /// Load Zip:// Virtual Directory (implementation of zip branch for loadDirectory).
  ///
  /// End strictly model local/remote branch: currentPath/currentFiles, reloading state,
  /// Persistence + notifyListeners.zip parsing failed (file deleted/damaged/ password required)
  /// Back to the real parent directory where Zip is, never leave Tab on a virtual path that can't be opened.
  Future<void> _loadZipDirectory(String virtualPath, {bool showLoading = true, bool recordHistory = true}) async {
    final tab = activeTab;
    if (showLoading) {
      tab.isLoading = true;
      notifyListeners();
    }
    // The general mechanism of historical stubs push: entering zip and zip entry subdirectories record history.
    // Returns key/hand gesture back to natural work (the last line of the zip root is the actual directory where it is).
    if (recordHistory && virtualPath.isNotEmpty) {
      _pushPathToHistory(virtualPath);
    }
    final (zipPath, internalDir) = FileUtils.parseZipVirtualPath(virtualPath);

    // V1 does not support encrypt Zip password process. Encryption markers are extrapolated when indexing is parsed in the area of separation.
    // No more synchronisation of ZipDecoder.decodeBuffer (large ZIP card UI).
    try {
      final index = await _getZipArchiveCached(zipPath);
      if (index == null) {
        // Zip file does not exist/is empty/solved failed: back to the real parent directory after hint.
        _showZipOpenFailedToast(zipPath);
        await _fallbackZipToParent(tab, zipPath, showLoading: showLoading, recordHistory: recordHistory);
        return;
      }
      if (index.hasEncryptedEntries) {
        _showZipPasswordRequiredToast();
        await _fallbackZipToParent(tab, zipPath, showLoading: showLoading, recordHistory: recordHistory);
        return;
      }
      tab.currentPath = virtualPath;
      tab.currentFiles = _buildZipEntries(index, zipPath, internalDir);
    } catch (e) {
      debugPrint('[Z3nF113] Failed to load archive directory: $e');
      // Like remote branch policy: failure is not clear about the old list (user does not see content disappearing).
      // But the path must roll back to avoid a misalignment between bread crumbs and content.
      tab.currentPath = virtualPath;
    }
    tab.isLoading = false;
    _persistTabs();
    notifyListeners();
  }

  /// Opens zip:// virtual path-directed archive entries (the entry point where the browse file clicks,
  /// called by [openFile].
  ///
  /// Entry is first released to a temporary directory (zip_preview, empty before writing - preview residues)
  /// No reuse value, overwrite by session to prevent inflated directories) and go [openFileNatively]
  /// Distribute built-in viewer by extension. image collection zip all images in the same directory are released once and for all
  /// ImageViewerScreen, supports right-and-left slide (move from viewer lot preview).
  Future<void> openZipEntry(BuildContext context, String virtualPath) async {
    final (zipPath, internalPath) = FileUtils.parseZipVirtualPath(virtualPath);
    final entryPath = internalPath.replaceAll(RegExp(r'/+$'), '');
    if (entryPath.isEmpty) return;
    final entryName = p.basename(entryPath);
    try {
      if (_zipPasswordRequired(zipPath)) {
        _showZipPasswordRequiredToast();
        return;
      }
      final isImage = FileUtils.isImage(entryName);
      // Image: Take the current zip view entry from the directory list of images (openFile split when occurring)
      // Tab will be parked in a zip view; not available or degraded to open only the current image.
      List<String> entries;
      if (isImage) {
        final siblingEntries = activeTab.currentFiles
            .where((f) => !f.isDirectory && FileUtils.isImage(f.name) && f.path.startsWith('zip://$zipPath|'))
            .map((f) => FileUtils.parseZipVirtualPath(f.path).$2.replaceAll(RegExp(r'/+$'), ''))
            .where((e) => e.isNotEmpty)
            .toList();
        if (!siblingEntries.contains(entryPath)) siblingEntries.add(entryPath);
        entries = siblingEntries;
      } else {
        entries = <String>[entryPath];
      }

      final map = await ArchiveService.extractEntriesToBytes(zipPath, entries);
      final tempDir = await _prepareZipPreviewTempDir();
      final validEntries = <String>[];
      final tempPaths = <String, String>{};
      for (final entry in entries) {
        final bytes = map[entry];
        if (bytes == null || bytes.isEmpty) continue;
        final tempFile = File(p.join(tempDir.path, p.basename(entry)));
        await tempFile.writeAsBytes(bytes);
        validEntries.add(entry);
        tempPaths[entry] = tempFile.path;
      }
      if (validEntries.isEmpty) {
        throw Exception(L10n.of(context).archive_unsupported_format);
      }
      if (!context.mounted) return;

      if (isImage) {
        final initialIdx = validEntries.indexOf(entryPath);
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => ImageViewerScreen(
              imagePath: tempPaths[validEntries[initialIdx >= 0 ? initialIdx : 0]]!,
              siblingPaths: validEntries.map((e) => tempPaths[e]!).toList(),
            ),
          ),
        );
      } else {
        await openFileNatively(context, tempPaths[entryPath] ?? tempPaths[validEntries.first]!);
      }
    } catch (e) {
      debugPrint('[Z3nF113] Failed to open entry in archive: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).archive_open_failed_with_reason(e.toString())),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  /// Prepare sip entry for preview of the temporary directory: total empty reconstruction before writing (session overwrite policy).
  Future<Directory> _prepareZipPreviewTempDir() async {
    final base = await getTemporaryDirectory();
    final dir = Directory(p.join(base.path, 'zip_preview'));
    if (dir.existsSync()) {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
    dir.createSync(recursive: true);
    return dir;
  }

  /// "Press to Current Position": depress the zip:// entry (file or directory tree) into the true compact package
  /// Parent Directory (moved from ArchiveViewerScreen._extractItemOut), refreshed after completion.
  /// directory entry collects all file entries in its sub-trees.
  //. The return has been successful.
  Future<bool> extractZipEntriesToParent(List<String> virtualPaths) async {
    if (virtualPaths.isEmpty) return false;
    final (zipPath, _) = FileUtils.parseZipVirtualPath(virtualPaths.first);
    final destDir = p.dirname(zipPath);
    final ok = await _extractZipEntriesToDir(virtualPaths, destDir);
    if (ok) {
      // Refresh target directory: The view will jump from the zip inside to the real directory, and the user can see the result directly.
      await loadDirectory(destDir, showLoading: false);
    }
    return ok;
  }

  /// Unlock zip://entry (file or directory tree) to share ** the specified ** real directory.
  /// only write the disk without refreshing the view (paint to the real directory / depress to the parent directory and decide to close).
  Future<bool> _extractZipEntriesToDir(List<String> virtualPaths, String destDir) async {
    if (virtualPaths.isEmpty) return false;
    final (zipPath, _) = FileUtils.parseZipVirtualPath(virtualPaths.first);
    try {
      if (_zipPasswordRequired(zipPath)) {
        _showZipPasswordRequiredToast();
        return false;
      }
      final index = await _getZipArchiveCached(zipPath);
      if (index == null) {
        _showZipOpenFailedToast(zipPath);
        return false;
      }
      // Expands the selection: files are collected directly; directory entries collect all file entries in their subtrees,
      // And recording the "Inner Root-" Target Directory Map used to restore the directory structure.
      final fileEntries = <String>[];
      final dirRoots = <String, String>{};
      for (final vp in virtualPaths) {
        final (zp, ip) = FileUtils.parseZipVirtualPath(vp);
        // Batch selection of cross-archives v1 not supported, silent skipping (Browsing Page Selection Set isolated by tab, not normally able to get here)
        if (zp != zipPath) continue;
        final entry = ip.replaceAll(RegExp(r'/+$'), '');
        if (entry.isEmpty) continue;
        if (vp.endsWith('/')) {
          dirRoots[entry] = p.basename(entry);
          fileEntries.addAll(index.fileNamesUnder(entry));
        } else {
          fileEntries.add(entry);
        }
      }
      if (fileEntries.isEmpty) {
        // Not normally here (Accurate file/direction after path format has been restored); logbook for easy diagnosis.
        debugPrint('[Z3nF113] Extract zip entries: no extractable file entries collected $virtualPaths');
        return false;
      }

      final map = await ArchiveService.extractEntriesToBytes(zipPath, fileEntries);
      for (final entry in map.entries) {
        final bytes = entry.value;
        if (bytes == null || bytes.isEmpty) continue;
        if (ArchiveService.isNoopExtractEntry(entry.key)) continue;
        String? destPath;
        for (final root in dirRoots.keys) {
          if (entry.key.startsWith('$root/')) {
            destPath = ArchiveService.safeExtractPath(
              destDir,
              p.join(dirRoots[root]!, entry.key.substring(root.length + 1)),
            );
            break;
          }
        }
        destPath ??= ArchiveService.safeExtractPath(destDir, p.basename(entry.key));
        if (destPath == null) {
          throw ArchiveUnsafeEntryException(entry.key);
        }
        final destFile = File(destPath);
        await destFile.create(recursive: true);
        await destFile.writeAsBytes(bytes);
      }
      return true;
    } catch (e) {
      debugPrint('[Z3nF113] Failed to extract zip entries: $e');
      final ctx = _gateContext(null);
      if (ctx != null && ctx.mounted) {
        ScaffoldMessenger.of(ctx).showSnackBar(
          SnackBar(
            content: Text(L10n.of(ctx).archive_extract_failed_with_reason(e.toString())),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return false;
    }
  }

  // --zip:// writing operations (v2: .zip only supports rewriting; tar/7z/rr et al. keep read-only)
  //
  // Take all rewrite links to read the original package - > Modify Entry Set - < Encoding- > Temporary File - ~ Atom Replace
  // (ArchiveService.rewriteZipArchive), when failed, the Zip is intact and the cache fails to refresh the view.

  /// Take the l10n by context and play a zip light hint (SnackBar without BuildContext).
  void _showZipL10nToast(String Function(L10n l10n) text) {
    try {
      final ctx = _gateContext(null);
      if (ctx != null && ctx.mounted) {
        _showZipToast(text(L10n.of(ctx)));
      }
    } catch (_) {}
  }

  /// rewrite [zipPath] (delete/rename/additional combination) and replace the original file with a successful atom,
  /// Failed to resolve cache. Returns successful; failed past, original zip unaffected.
  ///
  /// Temporary file with original Zip directory with partition (rename only possible atom), clean up when failed.
  Future<bool> _rewriteZipFile(
    String zipPath, {
    List<String> deletePaths = const <String>[],
    Map<String, String> renamePaths = const <String, String>{},
    Map<String, Uint8List?> addEntries = const <String, Uint8List?>{},
  }) async {
    // Format boundary: Zip only has universal rewrite capability (tar/7z/rar cannot rewrit)
    if (!zipPath.toLowerCase().endsWith('.zip')) {
      _showZipL10nToast((l10n) => l10n.archive_unsupported_format);
      return false;
    }
    if (_zipPasswordRequired(zipPath)) {
      _showZipPasswordRequiredToast();
      return false;
    }
    final tempPath = p.join(p.dirname(zipPath), '.${p.basename(zipPath)}.zftmp');
    final tempFile = File(tempPath);
    bool ok = false;
    Object? err;
    try {
      ok = await ArchiveService.rewriteZipArchive(
        archivePath: zipPath,
        tempOutputPath: tempPath,
        deletePaths: deletePaths,
        renamePaths: renamePaths,
        addEntries: addEntries,
      );
    } catch (e) {
      err = e;
    }
    if (!ok) {
      if (tempFile.existsSync()) {
        try { tempFile.deleteSync(); } catch (_) {}
      }
      _showZipL10nToast((l10n) => '${l10n.msg5fa802be}: ${err ?? l10n.archive_unsupported_format}');
      return false;
    }
    // Atom replacement: POSIX directly rename overlay; Windows/part FS will fail for an existing target.
    // Delete the original file before rename and then return it back to its original path when it fails.
    try {
      try {
        if (tempFile.existsSync()) {
          // Circumvention "Target exists to cause rename failure": same partition rename failed very quickly, try it first
          tempFile.renameSync(zipPath);
        }
      } catch (_) {
        if (File(zipPath).existsSync()) {
          try { File(zipPath).deleteSync(); } catch (_) {}
        }
        tempFile.renameSync(zipPath);
      }
    } catch (e) {
      debugPrint('[Z3nF113] Zip atomic replacement failed: $e');
      if (!File(zipPath).existsSync() && tempFile.existsSync()) {
        // Back to the bottom: the original package has been deleted and failed to replace it, copying the rewrite results back into the same path
        try { tempFile.copySync(zipPath); } catch (_) {}
      }
      if (tempFile.existsSync()) {
        try { tempFile.deleteSync(); } catch (_) {}
      }
      _showZipL10nToast((l10n) => '${l10n.msg5fa802be}: ${e.toString()}');
      return false;
    }
    // The resolution in the memory after rewriting has expired and must expire (browsing/follow-up will be revisited)
    _zipArchiveCache.remove(zipPath);
    clearFolderItemCountsCache();
    return true;
  }

  /// Rewrite and refresh the current view: The active tab reloads the table with the current virtual path when it stops in this zip view.
  Future<void> _refreshAfterZipRewrite(String zipPath) async {
    if (activeTab.currentPath.startsWith('zip://$zipPath|')) {
      await loadDirectory(activeTab.currentPath, showLoading: false);
    }
  }

  /// Collects a list of sub-tree entries to the table of contents in zp (the entry in the index has been regularized).
  List<String> _collectZipSubtreeFiles(ArchiveIndex index, String dirEntry) {
    return index.fileNamesUnder(dirEntry);
  }

  /// Collect real file system source to "add in zip" entry set: file reading bytes; directory collection in return
  /// All files + empty directory. Old entries with the same name appear in [deletePaths].
  Future<void> _collectRealEntriesForZip(
    String srcPath,
    String destInternalPrefix,
    Map<String, Uint8List?> addEntries,
    Set<String> deletePaths,
  ) async {
    String destKey(String name) => destInternalPrefix + name;

    final type = FileSystemEntity.typeSync(srcPath);
    if (type == FileSystemEntityType.file) {
      final f = File(srcPath);
      final bytes = await f.readAsBytes();
      final key = destKey(p.basename(srcPath));
      addEntries[key] = bytes;
      deletePaths.add(key);
      return;
    }
    if (type != FileSystemEntityType.directory) return;
    final dir = Directory(srcPath);
    if (!dir.existsSync()) return;
    final baseName = p.basename(srcPath);
    final rootPrefix = '$destInternalPrefix$baseName/';
    bool hasChildren = false;
    // Whole-subtree enumeration runs in an isolate: same ANR root cause as the
    // paste path (issue #62). File contents still go through async
    // readAsBytes (each await yields the main thread). followLinks keeps the
    // default semantics of listSync(recursive: true).
    final List<List<Object?>> entries;
    try {
      entries = await _enumerateDirSubtreeInIsolate(srcPath, true);
    } catch (_) {
      return;
    }
    for (final entry in entries) {
      final entityPath = entry[0] as String;
      final isDir = entry[1] as bool;
      hasChildren = true;
      final rel = p.relative(entityPath, from: srcPath).replaceAll('\\', '/');
      if (isDir) {
        final key = '$rootPrefix$rel/';
        // An empty directory is added to the net entry; non-empty directory entries can be omitted (file path hidden directory)
        if (!addEntries.containsKey(key)) {
          addEntries[key] = null;
        }
      } else {
        final key = '$rootPrefix$rel';
        try {
          addEntries[key] = await File(entityPath).readAsBytes();
          deletePaths.add(key);
        } catch (_) {}
      }
    }
    if (!hasChildren) {
      // Completely empty directory: only add directory entries themselves
      addEntries[rootPrefix] = null;
      deletePaths.add(rootPrefix);
    }
  }

  /// zip:// Entry delete (single item/multiple share): remove entry from belonging Zip and refresh view.
  Future<void> deleteZipEntries(List<String> virtualPaths) async {
    if (virtualPaths.isEmpty) return;
    final (zipPath, _) = FileUtils.parseZipVirtualPath(virtualPaths.first);
    final deletePaths = <String>[];
    for (final vp in virtualPaths) {
      final (zp, ip) = FileUtils.parseZipVirtualPath(vp);
      if (zp != zipPath) continue; // Cross-Batch Selection does not belong to this deletion
      final entry = ip.replaceAll(RegExp(r'/+$'), '');
      if (entry.isEmpty) continue;
      deletePaths.add(vp.endsWith('/') ? '$entry/' : entry);
    }
    if (deletePaths.isEmpty) return;
    final ok = await _rewriteZipFile(zipPath, deletePaths: deletePaths);
    if (ok) await _refreshAfterZipRewrite(zipPath);
  }

  /// zip:// entry renamed: file changed last paragraph name; directory changed tree after subtree.
  /// Same name check ([validateFileName]) to rename after a real path.
  Future<void> renameZipEntry(String oldVirtualPath, String newName, [BuildContext? context]) async {
    final nameProblem = validateFileName(newName);
    if (nameProblem != null) {
      debugPrint('[Z3nF113] Rename inside zip rejected ($nameProblem): $newName');
      if (context != null && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(fileNameProblemText(L10n.of(context), nameProblem)),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    final (zipPath, internalPath) = FileUtils.parseZipVirtualPath(oldVirtualPath);
    final isDir = oldVirtualPath.endsWith('/');
    final entry = internalPath.replaceAll(RegExp(r'/+$'), '');
    if (entry.isEmpty) return; // Zip, there's no name to change.
    final slash = entry.lastIndexOf('/');
    final parent = slash >= 0 ? entry.substring(0, slash) : '';
    final newEntry = parent.isEmpty ? newName : '$parent/$newName';
    final newKey = isDir ? '$newEntry/' : newEntry;
    final oldKey = isDir ? '$entry/' : entry;

    // Conflict of same name: Refuse when an entry with the same name (file/face directory) already exists in zip to avoid silent confusion
    final index = await _getZipArchiveCached(zipPath);
    if (index == null) {
      _showZipOpenFailedToast(zipPath);
      return;
    }
    for (final e in index.entries) {
      if (e.name == newEntry || e.name == newKey) {
        _showZipL10nToast((l10n) => l10n.msg_file_exists);
        return;
      }
    }

    final ok = await _rewriteZipFile(zipPath, renamePaths: {oldKey: newKey});
    if (ok) await _refreshAfterZipRewrite(zipPath);
  }

  /// Paste to directory in zp: add clipboard entries to target Zip.
  ///
  /// Source three forms:
  /// - same package zp:// cut = move, directly change sub-tree prefix (renamePaths, zero excess read byte);
  /// - Copy (synthetic/cross-package) or cross-blank cutting = source entry unpressure bytes addition (cross-Backing rewrite source package delete);
  /// - Real file/ table of contents = read bytes inverted additions (list with relative structure, empty directory construction entry).
  /// Same name overwrite: target has been entered in deletePaths once before adding.
  Future<void> _pasteIntoZipView({required bool clearAfterPaste}) async {
    if (_clipboardPaths.isEmpty) return;
    final (zipPath, internalDir) = FileUtils.parseZipVirtualPath(activeTab.currentPath);
    final targetDir = internalDir.endsWith('/') ? internalDir : '$internalDir/';
    final isCut = _isCut;

    final addEntries = <String, Uint8List?>{};
    final deletePaths = <String>{};
    final renamePaths = <String, String>{};
    final realCutPaths = <String>[];
    final crossZipCut = <String, List<String>>{};

    for (final src in List<String>.from(_clipboardPaths)) {
      if (src.startsWith('zip://')) {
        final (srcZip, srcInternal) = FileUtils.parseZipVirtualPath(src);
        final srcEntry = srcInternal.replaceAll(RegExp(r'/+$'), '');
        if (srcEntry.isEmpty) continue;
        final srcIsDir = src.endsWith('/');
        final name = srcEntry.split('/').last;
        if (name.isEmpty) continue;
        final destKey = '$targetDir$name';
        if (srcZip == zipPath && isCut) {
          // Same bag cut = Move: whole tree prefix changed name
          renamePaths[srcIsDir ? '$srcEntry/' : srcEntry] = srcIsDir ? '$destKey/' : destKey;
        } else {
          // Copy (with/cross package) or cross-pack: unpressure bytes add
          final index = await _getZipArchiveCached(srcZip);
          if (index == null) {
            _showZipOpenFailedToast(srcZip);
            continue;
          }
          final files = srcIsDir ? _collectZipSubtreeFiles(index, srcEntry) : <String>[srcEntry];
          if (files.isEmpty && !srcIsDir) continue;
          final map = await ArchiveService.extractEntriesToBytes(srcZip, files);
          for (final e in map.entries) {
            if (e.value == null) continue;
            final rel = srcIsDir ? e.key.substring(srcEntry.length + 1) : name;
            final key = srcIsDir ? '$destKey/$rel' : destKey;
            addEntries[key] = e.value;
            deletePaths.add(key);
          }
          if (isCut && srcZip != zipPath) {
            crossZipCut.putIfAbsent(srcZip, () => []).add(srcIsDir ? '$srcEntry/' : srcEntry);
          }
        }
      } else {
        // Real file/ directory source: read bytes resumed
        await _collectRealEntriesForZip(src, targetDir, addEntries, deletePaths);
        if (isCut) realCutPaths.add(src);
      }
    }
    if (addEntries.isEmpty && renamePaths.isEmpty) return;

    activeTab.isLoading = true;
    notifyListeners();
    final bool ok;
    try {
      ok = await _rewriteZipFile(
        zipPath,
        deletePaths: deletePaths.toList(),
        renamePaths: renamePaths,
        addEntries: addEntries,
      );
      if (ok) {
        // Cut-out end: real source delete (go deleteFile: Wastebin/limited path semantic),
        // Rewrite and delete cross-package in source package.
        for (final rp in realCutPaths) {
          try { await deleteFile(rp); } catch (e) { debugPrint('[Z3nF113] Failed to delete real source after paste inside zip: $e'); }
        }
        for (final e in crossZipCut.entries) {
          await _rewriteZipFile(e.key, deletePaths: e.value);
        }
        await _refreshAfterZipRewrite(zipPath);
      }
    } finally {
      activeTab.isLoading = false;
      notifyListeners();
    }
    if (isCut || clearAfterPaste) _clearActiveClipboard();
  }

  /// zip:// Clipboard entry paste to the real directory: unpressure writing (remove entries from source package after cutting successfully).
  /// returns true to mean that all clipboards are zp:// entries (processed); mixed source returns false,
  /// Continue normal links after [_pasteFileToTab] removes zp://.
  Future<bool> _pasteZipClipboardEntriesToRealDir({required bool clearAfterPaste}) async {
    final zipSrc = _clipboardPaths.where((sp) => sp.startsWith('zip://')).toList();
    if (zipSrc.isEmpty) return false;
    // Remote/encrypted target directory does not support the writing of zip entries (uplinking is not connected to Zip://source)
    if (activeTab.isRemote || activeTab.isCryptRemote) {
      _showZipL10nToast((l10n) => l10n.archive_unsupported_format);
      if (_clipboardPaths.every((sp) => sp.startsWith('zip://'))) {
        if (_isCut || clearAfterPaste) _clearActiveClipboard();
        return true;
      }
      return false;
    }
    final destDir = activeTab.currentPath;
    activeTab.isLoading = true;
    notifyListeners();
    final bool ok;
    try {
      ok = await _extractZipEntriesToDir(zipSrc, destDir);
      if (ok && _isCut) {
        // Cut: Delete the corresponding entry from the source-by-source package after success
        final byZip = <String, List<String>>{};
        for (final vp in zipSrc) {
          final (zp, ip) = FileUtils.parseZipVirtualPath(vp);
          final entry = ip.replaceAll(RegExp(r'/+$'), '');
          if (entry.isEmpty) continue;
          byZip.putIfAbsent(zp, () => []).add(vp.endsWith('/') ? '$entry/' : entry);
        }
        for (final e in byZip.entries) {
          await _rewriteZipFile(e.key, deletePaths: e.value);
        }
      }
    } finally {
      activeTab.isLoading = false;
      notifyListeners();
    }
    if (ok) await loadDirectory(destDir, showLoading: false);
    if (ok && (_isCut || clearAfterPaste)) _clearActiveClipboard();
    return _clipboardPaths.every((sp) => sp.startsWith('zip://'));
  }

  Future<void> loadDirectory(String path, {bool showLoading = true, bool clearCache = false, bool recordHistory = true, bool forceRefresh = false}) async {
    // Mark "This tab has tried to list." Restored tabs (open "Remember Last Open Folder")
    // currentFiles is an empty constant list, but the directory has never been listed --
    // This has to be distinguished from "it's an empty directory": the former has to add a list and the latter doesn't have to.
    // At the forefront of the approach: any branch, success or failure is considered to have been tried.
    // Avoid automatic retrying of an unopenable directory for each switch. Details
    // [FolderTab.hasLoaded] and [ensureTabContentLoaded].
    activeTab.hasLoaded = true;

    // - - browsing branches in archives (zip://, read-only) -
    // At the top of all branches: zp:// is not a real file system path and must not fall below
    // Remote flip / local column directory logic. Keep when entering zip view in remote/ encrypted tab
    // The isRemote sign is still in motion (remote:// path can still be taken over by remote branch on return to the historical store).
    //
    // Two-window synonym: clicks that occur via _openFolder-> setActivePane activates
    // loadDirectoryForTab.
    // So what this branch has written to activeTab is the tab, another window, "The window that hit."
    // The path/content remains intact - exactly the same mechanism as access to the general subdirectories.
    if (path.startsWith('zip://')) {
      await _loadZipDirectory(path, showLoading: showLoading, recordHistory: recordHistory);
      return;
    }

    // ── Remote → Local transition guard ──
    // When the current tab is in remote mode, but the requested path is clearly a local storage path (e.g. from combination)
    // Hagen's history store is returned to the local root directory. Auto exits remote mode and avoids using remote clients locally
    // Path requests to return empty list.
    if (activeTab.isRemote && activeTab.remoteClient != null && _isPathOnLocalStorage(path)) {
      // The load during transmission (including cancellation) should not be converted to local from remote Tab, otherwise it would appear.
      // The phenomenon of "browsing a remote server but turning into a local page" is allowed to flip after transmission.
      if (_isPasting) {
        debugPrint('[Z3nF113] loadDirectory skipped remote-to-local flip (transfer in progress): $path');
        notifyListeners();
        return;
      }
      final client = activeTab.remoteClient;
      activeTab.remoteClient = null;
      activeTab.remoteConnection = null;
      activeTab.isRemote = false;
      if (client != null) {
        unawaited(client.disconnect().catchError((_) {}));
      }
      notifyListeners();
      // Keep going down to the local branch.
    }

    // ─ --- Remote directory "Auto-ID remote encrypted directory" -- -- --- -- --— -- -- — -- -- - -- – — — - —
    //
    // Users may not enter from the safe, but directly view that encrypted directory in a remote connection.
    // At this point, the path is a backend real path (not cryptremote://) and old implementation falls into normal distance below
    // The branch directly lists the base32 password -- in the same directory, it's explicit from the safe.
    // "Incoming from a remote client is a bunch of ciphertext letters." Rewrited to an encrypted view when hitting the register.
    if (!path.startsWith('cryptremote://') &&
        !path.startsWith('remote://') &&
        activeTab.isRemote &&
        activeTab.remoteConnection != null) {
      // Automatically identify only "real serviceend path": starts with '/' and does not contain scheme colons or `|`
      // Separator. Otherwise a deformed path (e.g. '/cryptremote:') from an entrance such as a bread crumb will be misdirected
      // Register form, which is then forced into the cryptremote branch, using a garbage end path directory --
      // WebDAV No time spent hanging (page frozen, remote directory restored). Details are available at WORKLOG.
      if (path.startsWith('/') && !path.contains(':') && !path.contains('|')) {
        final connId = activeTab.remoteConnection!.id;
        if (await _isUnderRemoteCryptDir(
          connId,
          path,
          includeAuto: CryptAutoEncryptService.instance.autoAssociateRemote,
        )) {
          await loadDirectory(
            'cryptremote://$connId|$path',
            showLoading: showLoading,
            clearCache: clearCache,
            recordHistory: recordHistory,
            forceRefresh: forceRefresh,
          );
          return;
        }
      }
    }

    // -- Remote Encryption Directory Branch (cryptremote://, client decrypt, support for reading and writing) -
    // The password is on the original backend, the client pulls and decrypts the display by block; repeats all the capabilities of the home page.
    //
    // - isCryptRemote Previously** Only authentically below, never refilled**, residual after re-use/toggle directory:
    // Multiple browsing pages (painting streams, menus, FAB, directory_screen) are judged to lead to residual effects.
    // The non-encrypted remote directory is treated as encrypted remote processing.
    if (!path.startsWith('cryptremote://') && activeTab.isCryptRemote) {
      activeTab.isCryptRemote = false;
    }
    if (path.startsWith('cryptremote://')) {
      if (showLoading) {
        activeTab.isLoading = true;
        notifyListeners();
      }
      if (recordHistory && path.isNotEmpty) {
        _pushPathToHistory(path);
      }
      try {
        await _ensureCryptMountsLoaded();
        var mount = CryptStreamServer.instance.findRemoteMount(path);
        mount ??= await _buildRemoteMountForPath(path);
        if (mount == null) throw StateError('Remote encrypted mount not found: $path');
        if (CryptStreamServer.instance.findRemoteMount(path) == null) {
          CryptStreamServer.instance.registerRemoteMount(mount);
        }
        NetworkConnectionModel? conn;
        for (final c in NetworkConnectionsService.getConnections()) {
          if (c.id == mount.remoteConnId) {
            conn = c;
            break;
          }
        }
        if (conn == null) throw StateError('Remote connection not found: ${mount.remoteConnId}');
        // Reuse long connection: maintain connection during page browsing and separate from closeTab when leaving/closing tab.
        final client = NetworkConnectionsService.buildRemoteClient(conn);
        await client.connect();
        // When switching from the normal remote directory "Auto-Recognizance", the old connection must be clearly disconnected or leaked.
        final prevClient = activeTab.remoteClient;
        if (prevClient != null) {
          unawaited(prevClient.disconnect().catchError((_) {}));
        }
        activeTab.remoteClient = client;
        activeTab.remoteConnection = conn;
        activeTab.isRemote = true;
        activeTab.isCryptRemote = true;
        activeTab.currentPath = path;
        final lister = RemoteCryptDirectoryLister(mount, client);
        final entries = await lister.listDirectory(path, showHidden: _showHiddenFiles);
        final folders = <FileItemModel>[];
        final files = <FileItemModel>[];
        for (final e in entries) {
          final item = _cryptRemoteEntryToFileItem(e, mount);
          if (e.isDirectory) {
            folders.add(item);
          } else {
            files.add(item);
          }
        }
        _sortList(folders, path);
        _sortList(files, path);
        activeTab.currentFiles = [...folders, ...files];
        debugPrint('[Z3nF113] Remote encryption directory loaded: $path, directories ${folders.length} / files ${files.length}'
            '${files.isNotEmpty ? ', first item ${files.first.name}' : ''}');
      } catch (e) {
        debugPrint('[Z3nF113] Failed to load remote encryption directory: $e');
        // The list fails to be empty (the user mistakenly thinks the file is missing), keeping the last list or leaving it empty.
        activeTab.currentFiles = activeTab.currentFiles;
      }
      activeTab.isLoading = false;
      _persistTabs();
      notifyListeners();
      return;
    }

    // ── Remote branch ──
    if (activeTab.isRemote && activeTab.remoteClient != null) {
      // If the current tab/path is being uploaded and finally awaiting finalisation, inhibits the refilling of the visible directory.
      // This way, even if loadDirectory is called at the loadDirectory entry point by hand and refresh / page re-enter, it will not be opened
      // The staging meso-state stored on this machine is exposed to the user.
      // It'll come out on its own.
      if (_pendingFinalizePaths[_activeTabIndex]?.contains(path) == true) {
        debugPrint('[Z3nF113] loadDirectory suppressed for pending finalize: tab=$_activeTabIndex path=$path');
        return;
      }
      if (showLoading) {
        activeTab.isLoading = true;
        notifyListeners();
      }
      // Record New Paths to History (for forward/backward navigation)
      if (recordHistory && path.isNotEmpty) {
        _pushPathToHistory(path);
      }
      // Remember the path before entering: roll back when the list fails (see bottom catch), otherwise the crumbs will
      // Stop at the target path and the content remains on the top level.
      final String previousPath = activeTab.currentPath;
      try {
        activeTab.currentPath = path;
        List<RemoteFileItem> remoteItems;
        try {
          remoteItems = await activeTab.remoteClient!.listDirectory(path, forceRefresh: forceRefresh);
        } catch (e) {
          // Automatically reconnect and try again when the session is retrieved by the system/server (cut backstage, network switch).
          // Otherwise, the user returns to the directory it sees will always fail to load and can only exit the connection re-introduction.
          final lost = !activeTab.isCryptRemote && isRemoteConnectionLostError(e);
          WebdavDebugLog.log(
            '[smb] load FAIL path=$path lost=$lost err=$e',
          );
          if (!activeTab.isCryptRemote && lost) {
            final reconnected = await _rebuildRemoteClient(activeTab);
            if (!reconnected) rethrow;
            debugPrint('[Z3nF113] Directory listing failed; reconnected and retried: $path');
            remoteItems = await activeTab.remoteClient!
                .listDirectory(path, forceRefresh: true);
            WebdavDebugLog.log('[smb] load RETRY OK after rebuild path=$path items=${remoteItems.length}');
          } else {
            rethrow;
          }
        }
        // - Here** Do not ** Order again: `_sortList` below will be sorted by user settings
        // Full re-allocation (name/time/size/type) and `[...remoteFolders, ...remoteFiles]`
        // Guaranteed "list in front." There was another `remoteItems.sort` here.
        // toLowerCase comparison, when the same list equals a white line -- big directory (thousands)
        // O(n log n) is a purely foregone addition to the cost of promoting delays in directory entry.
        // "Autoconnected Remote Encryption File": Determined locally with a list just pulled (zero additional request),
        // Click to register as "associated remote encryption directory". Use unawaited --certificate failed/unhit
        // None of this should affect the directory, let alone slow it down.
        // "Autoconnected Remote Encryption File": Determined locally with a list just pulled (zero additional request),
        // Hits are registered as "associated remote encryption directory".
        //
        // This is **await** (not unawaited): Once registered successfully, you must press the encrypted view
        // Reload the directory and the user will see it immediately. Earlier, fire-and-forget, this time.
        // The list produces a password as it is, and the user does not usually actively enter the directory again -- in the form of
        // "The switch is open and nothing happens."
        //
        // Read only the list available in memory, up to 200 checkbacks of pure CPU; missed
        // Only two SharedPreferences/ secure store readings relative to the network of the directory itself
        // The round trip can be ignored.
        final assocConnId = activeTab.remoteConnection?.id;
        if (assocConnId != null && assocConnId.isNotEmpty) {
          final serverDir = _serverPathFromBrowserPath(path);
          if (serverDir.startsWith('/')) {
            final newlyAssociated = await _maybeAutoAssociateRemoteDir(
              assocConnId,
              serverDir,
              remoteItems,
            );
            if (newlyAssociated) {
              await loadDirectory(
                'cryptremote://$assocConnId|$serverDir',
                showLoading: showLoading,
                clearCache: clearCache,
                recordHistory: recordHistory,
                forceRefresh: forceRefresh,
              );
              return;
            }
          }
        }
        activeTab.currentFiles = remoteItems
            .map((r) => FileItemModel.fromRemoteFileItem(r))
            .toList();
        // Apply top logic (same as local directory)
        final remoteFolders = activeTab.currentFiles.where((e) => e.isDirectory).toList();
        final remoteFiles = activeTab.currentFiles.where((e) => !e.isDirectory).toList();
        _sortList(remoteFolders, path);
        _sortList(remoteFiles, path);
        activeTab.currentFiles = [...remoteFolders, ...remoteFiles];
      } catch (e) {
        debugPrint('Error loading remote directory: $e');
        WebdavDebugLog.log('[smb] load FINAL FAIL (keep-old-list + rollback path) path=$path err=$e');
        // Fix A (Question 1): Cancel/Web shaking/service end temporary error should not empty the displayed remote directory.
        // Keep the last successful list, avoid instantaneous emptying of the directory (user can pull down again). isLoading already has
        // Set lower false and notifyListeners(), no longer currentFiles = [].
        //
        // - but currentPath must roll back together: it has been changed to target path above, if only the old list is retained
        // If you don't roll back the path, there will be a Bread Shape entering Music.
        // Status (user feedback: multiple levels of directory after number sharing, no change below) and follow-up new/up upload sessions
        // Take this unbreakable path as a target. UI keeps "stay where it is."
        activeTab.currentPath = previousPath;
        // The failure must be seen by the user: otherwise "no response" after sharing the name, the user cannot distinguish between missing points or missing points.
        // Column directory failed. Bringing out real anomalies -- release package closed WebdavDebugLog,
        // The user screenshot is the only evidence on the scene.
        final ctx = _gateContext(null);
        if (ctx != null && ctx.mounted) {
          ScaffoldMessenger.of(ctx).showSnackBar(
            SnackBar(
              content: Text(L10n.of(ctx).ui_remote_load_failed('$e')),
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      }
      activeTab.isLoading = false;
      _persistTabs();
      notifyListeners();
      return;
    }

    // Normalize legacy sdcard paths to canonical /storage/emulated/0
    String resolvedPath = path.replaceAll(RegExp(r'/+'), '/');
    if (resolvedPath.startsWith('/sdcard')) {
      resolvedPath = resolvedPath.replaceFirst('/sdcard', '/storage/emulated/0');
    } else if (resolvedPath.startsWith('/mnt/sdcard')) {
      resolvedPath = resolvedPath.replaceFirst('/mnt/sdcard', '/storage/emulated/0');
    }
    // Windows Local Path to Contamination: Persistence tab may be collated with POSIX
    // Precursor `/` (e.g. `/D:\Users\...`), Directory.exists must fail and crash into restricted mode.
    // The browsing (zero effect on normal path) can be restored by removing the slash from front of the desktop.
    if (Platform.isWindows &&
        !resolvedPath.contains('://') &&
        RegExp(r'^/[A-Za-z]:[\\/]').hasMatch(resolvedPath)) {
      resolvedPath = resolvedPath.substring(1);
    }
    path = resolvedPath;

    if (clearCache) {
      clearFolderItemCountsCache();
    }
    if (currentPath != path) {
      _highlightedPaths.clear();
    }
    // Record New Paths to History (for forward/backward navigation)
    if (recordHistory && path.isNotEmpty) {
      _pushPathToHistory(path);
    }
    if (_storageVolumes.isEmpty) {
      _detectStorageVolumes();
    }

    if (showLoading) {
      activeTab.isLoading = true;
      notifyListeners();
    }

    activeTab.isRestrictedMode = isRestrictedPath(path);

    // "Closed but empty" tag: "The directory is really empty" and "not readable".
    // The old implementation failed to treat "list success but returns 0" and "list exception", so empty directory sessions
    // All the way down to the lower branch of permission, misreported as "need authorization" -- users delete the last one in a restricted directory.
    // The entry must be hit. Leave a pass here: as long as the opendir of a particular passage is released (even if at 0),
    // Just indicate the existence of the directory. The declaration is here to make it possible for a later restricted branch to read.
    var emptyButUsable = false;

    // — - Special handling of Android/data path (question: FUSE layer intercepting Shizuku shell in part ROM)
    // However, the standard Java File API is allowed to access) -- -- --— -- --- -- -- - -- -- — -- -- -- ... -- -- " -- --... -- --
    // Strategy: Try standard Directory.list() (no-restricted mode) first, and return directly if successful;
    // Failed or returned to empty Shizuku/root restricted mode.
    // This allows standard API to work (part of ROM behaviour) even if the Shizuku is intercepted by FUSE.
    if (activeTab.isRestrictedMode && _isRestrictedAndroidPath(path)) {
      // - ─ Android/data multi-level fallback strategy -- -- -- — — -- -- _ -- – — - — and —
      // 1a. Standard API (/storage/...): FUSE not at the threshold of exists() - part ROM
      // Block stat but release opendir, direct list() is more tolerant.
      // 1b. '/./' Variant Path (/storage/emulated/0/Android/./data): vivo et al.
      // ROM Interception for /Android/{data, obb} is based on path string matching and inserts '/./'
      // Component may be bypassed (user validated by custom path of the collection folder).
      // Entry path is normalized back to the standard path.
      // Original Path (/data/media/0/...): Kotlin Java File SH4PH (app in process).
      // 3. Shizuku/root shell: Bottom path double jump with FUSE straight path (see listFiles).
      // 4. SAF system authorization drive.
      debugPrint('[Z3nF113] Trying Android/data access for: $path');

      // 1a Detection: Opendir is released but returns 0 with emptyButUsable (see statement above).
      // The branch of restricted access distinguishes "directory vacuum" from "can't read."
      Future<List<FileItemModel>?> tryStandardApi(String target) async {
        try {
          final entities = await Directory(target).list().toList();
          debugPrint('[Z3nF113] Standard API ($target) returned ${entities.length} items');
          if (entities.isEmpty) {
            emptyButUsable = true; // Opendir is released - directory exists and empty
            return null;
          }
          // Stat, avoid a one-time simultaneous distribution of the big directory stat flood event cycle (with _listPlainDirectory).
          final items = <FileItemModel>[];
          const batch = 200;
          for (var i = 0; i < entities.length; i += batch) {
            final chunk = entities.skip(i).take(batch);
            items.addAll(await Future.wait(
                chunk.map((e) => FileItemModel.fromEntityAsync(e))));
            if (i + batch < entities.length) {
              await Future<void>.delayed(Duration.zero);
            }
          }
          final folders = <FileItemModel>[];
          final files = <FileItemModel>[];
          for (var item in items) {
            if (!_showHiddenFiles && item.isHidden) continue;
            if (item.isDirectory) {
              folders.add(item);
            } else {
              files.add(item);
            }
          }
          return [...folders, ...files];
        } catch (e) {
          debugPrint('[Z3nF113] Standard API exception for $target: $e');
          return null;
        }
      }

      // 1a. Criteria
      var stdItems = await tryStandardApi(path);
      // 1b. '/./' Variant Path (try only when standard path fails)
      final dotVariant = _androidDotVariantPath(path);
      if (stdItems == null && dotVariant != null) {
        stdItems = await tryStandardApi(dotVariant);
        if (stdItems != null) {
          debugPrint('[Z3nF113] Dot variant path worked: $dotVariant');
          stdItems = stdItems
              .map((it) => FileItemModel.fromCustom(
                    path: it.path.replaceAll('/Android/./', '/Android/'),
                    isDirectory: it.isDirectory,
                    size: it.size,
                    modified: it.modified,
                  ))
              .toList();
        }
      }
      // 1c. Path to zero wide character variants: inject zero wide characters into /Android/{data, obb} components
      // (U+200B). kernel case-fold unrepaired device, access control string matching
      // Unmatched and parsing is still folded back to the real directory, standard API can directly list the directory. Multiple injections
      // Positions are tried sequentially; after success, the entry path is downgraded back to the standard path.
      if (stdItems == null) {
        for (final variant in androidRestrictedVariants(path)) {
          final variantItems = await tryStandardApi(variant);
          if (variantItems == null) continue;
          debugPrint('[Z3nF113] Zero-width variant path worked: $variant');
          stdItems = variantItems
              .map((it) => FileItemModel.fromCustom(
                    path: normalizeVariantChildPath(it.path, variant, path),
                    isDirectory: it.isDirectory,
                    size: it.size,
                    modified: it.modified,
                  ))
              .toList();
          break;
        }
      }
      if (stdItems != null) {
        final folders = stdItems.where((e) => e.isDirectory).toList();
        final files = stdItems.where((e) => !e.isDirectory).toList();
        final filteredFiles = _filterType == FileFilterType.all
            ? files
            : files.where((e) => _matchesFilter(e.path)).toList();
        final filteredFolders = (_filterType != FileFilterType.all && _hideFoldersInFilter) ? <FileItemModel>[] : folders;
        _sortList(filteredFolders, path);
        _sortList(filteredFiles, path);
        _maybeWarmFolderSizesForSort(filteredFolders, path);
        activeTab.currentPath = path;
        activeTab.currentFiles = [...filteredFolders, ...filteredFiles];
        activeTab.isLoading = false;
        activeTab.needsPermission = false;
        activeTab.useRootMode = false;
        activeTab.useShizukuMode = false;
        _persistTabs();
        notifyListeners();
        return;
      }

      // 2. Original path (/data/media/0/...) circumvents FUSE - Java File API (app in process)
      final rawItems = await RootShizukuService.listRawPath(path, showHiddenFiles: _showHiddenFiles);
      debugPrint('[Z3nF113] Raw path (Kotlin) returned ${rawItems?.length ?? 'null'} items for $path');
      if (rawItems != null && rawItems.isNotEmpty) {
        activeTab.currentPath = path;
        activeTab.currentFiles = rawItems;
        activeTab.isLoading = false;
        activeTab.needsPermission = false;
        activeTab.useRootMode = false;
        activeTab.useShizukuMode = false;
        _persistTabs();
        notifyListeners();
        return;
      }

      // 3. Shizuku/root shell (double path), 4. SAF - Continue to go below restricted mode branch
    }

    if (activeTab.isRestrictedMode) {
      final status = await RootShizukuService.checkStatus();
      activeTab.isRootAvailable = status.isRootAvailable;
      // Shizuku has priority over Root: Shizuku is authorized by a clear behavior of the user that is more reliable than root detection.
      // Fix useRootMode Sticky Bug: Original logic BRANCH A condition
      // isRootAvailable & & (useRootMode - !isShizukuAvailable), first entering a restricted path
      // If Shizuku does not run + root error ->useRootMode=true->su failed - > empty even after.
      // Shizuku already authorized, useRootMode card true permanently walking root failed to navigate to an unlimited path
      // Shizuku has been authorized to go without useRootMode viscous influence.
      if (status.isShizukuAvailable && status.shizukuPermissionGranted) {
        activeTab.useShizukuMode = true;
        activeTab.useRootMode = false;
        activeTab.needsPermission = false;
      } else if (status.isRootAvailable) {
        activeTab.useRootMode = true;
        activeTab.useShizukuMode = false;
        activeTab.needsPermission = false;
      } else {
        // Neither Shizuku nor root is available -> Try SAF to authorize access
        // SAF is an official recommendation by Android 11+ to visit Android/data.
        // Do not need Shizuku or root to authorize through system file selection.
        if (_isRestrictedAndroidPath(path)) {
          final safItems = await _trySafAccess(path);
          if (safItems != null) {
            activeTab.currentPath = path;
            activeTab.currentFiles = safItems;
            activeTab.isLoading = false;
            activeTab.needsPermission = false;
            activeTab.useRootMode = false;
            activeTab.useShizukuMode = false;
            _persistTabs();
            notifyListeners();
            return;
          }
        }
        // - Exclude the directory before determining that it can't read: if either of 1a/1b/1c
        // The channel's opendir is released (only 0 items), indicating that the directory exists and is empty, direct to an empty directory
        // Show, don't play "need permission" -- otherwise the user deletes the last entry in the restricted directory.
        // It's like, "Delete the directory and screw it up."
        // Except: Android/{data, obb} The root layer is almost impossible to be empty (including at least an application package directory).
        // The word "empty" there is a ROM intercept, still handled according to authority.
        if (emptyButUsable && !_isAndroidDataObbRoot(path)) {
          debugPrint('[Z3nF113] Restricted dir confirmed empty (opendir ok): $path');
          activeTab.currentPath = path;
          activeTab.currentFiles = [];
          activeTab.isLoading = false;
          activeTab.needsPermission = false;
          activeTab.useRootMode = false;
          activeTab.useShizukuMode = false;
          _persistTabs();
          notifyListeners();
          return;
        }
        activeTab.needsPermission = true;
        activeTab.currentPath = path;
        activeTab.currentFiles = [];
        activeTab.isLoading = false;
        notifyListeners();
        return;
      }

      try {
        activeTab.currentPath = path;
        final items = await RootShizukuService.listFiles(path, useRoot: activeTab.useRootMode, showHiddenFiles: _showHiddenFiles);
        // Shizuku shell Both Paths Return to Empty Time (part of ROM e.g. vivo FUSE/SELinux Interception
        // shell, try SAF to authorize access as a final step.
        if (items.isEmpty && _isRestrictedAndroidPath(path)) {
          debugPrint('[Z3nF113] Shizuku returned empty for $path, trying SAF');
          final safItems = await _trySafAccess(path);
          if (safItems != null) {
            activeTab.currentFiles = safItems;
            activeTab.isLoading = false;
            _persistTabs();
            notifyListeners();
            return;
          }
          // Android/{data, obb} The root layer is almost impossible to empty (including at least a directory of applications).
          // The standard API/Variant path/original path/shell Double Path/SAF is determined to be all failed
          // ROM Interception: Presentation of restricted hint pages (including system-authorized buttons) instead of static directory
          // Avoids the misperception of a directory as empty (vivo authorized Shizuku postspace directory problem at root).
          if (_isAndroidDataObbRoot(path)) {
            debugPrint('[Z3nF113] All access methods blocked for $path, showing restricted banner');
            activeTab.currentFiles = [];
            activeTab.isLoading = false;
            activeTab.needsPermission = true;
            _persistTabs();
            notifyListeners();
            return;
          }
        }
        final folders = items.where((e) => e.isDirectory).toList();
        final files = items.where((e) => !e.isDirectory).toList();

        final filteredFiles = _filterType == FileFilterType.all
            ? files
            : files.where((e) => _matchesFilter(e.path)).toList();
        final filteredFolders = (_filterType != FileFilterType.all && _hideFoldersInFilter) ? <FileItemModel>[] : folders;

        _sortList(filteredFolders, path);
        _sortList(filteredFiles, path);
        activeTab.currentFiles = [...filteredFolders, ...filteredFiles];
      } catch (e) {
        debugPrint('Error loading restricted directory: $e');
        // Shizuku Try SAF when abnormal
        if (_isRestrictedAndroidPath(path)) {
          final safItems = await _trySafAccess(path);
          if (safItems != null) {
            activeTab.currentFiles = safItems;
            activeTab.isLoading = false;
            _persistTabs();
            notifyListeners();
            return;
          }
        }
        if (_isAndroidDataObbRoot(path)) {
          activeTab.currentFiles = [];
          activeTab.isLoading = false;
          activeTab.needsPermission = true;
          _persistTabs();
          notifyListeners();
          return;
        }
        activeTab.currentFiles = [];
      }
      activeTab.isLoading = false;
      notifyListeners();
      return;
    }

    activeTab.needsPermission = false;
    activeTab.useRootMode = false;
    activeTab.useShizukuMode = false;

    try {
      // -- Encrypted Mounting Point (CryptVFS): If the path is in an encrypted mount point, use the CryptVFS enumeration -
      await _ensureCryptMountsLoaded();
      // Priority is given to persistent mount points; if not, to detect "the existence of a ciphertext in the directory",
      // There are others that temporarily mount it -- overwrite "in situ encryption takes place in a root directory" or something.
      // It is strictly forbidden to build a persistent mount point, but the message must again be displayed in its original format.
      // The "auto-associated local encrypted files" switch is the main limiter for browsing pages to treat encrypted messages as an encrypted directory**
      // (2026-10-24 user panels): Page views displayed in the normal file system when closing -- encrypted directory
      // Displays a password, identical to "not recognized"; only when you turn on the switch will you be able to browse
      // Automatically identify and display the specified name.
      //
      // - Only "limiter" is shown here: `_analyzeCryptSource`/ `_needsLocalCryptAccess`
      // Waiting for the operational links to be checked for mount points, so the encrypted files can be opened, decrypted and moved.
      final assocLocalOn = CryptAutoEncryptService.instance.autoAssociateLocal;
      var cryptMount = assocLocalOn ? _findCryptMountForBrowse(path) : null;
      // Virtual paths (e.g. encrypted subfolders) do not exist on disks and have to be traced back to the ancestry directory in a hierarchy.
      // Otherwise, the encryption folder will be empty.
      if (assocLocalOn) {
        cryptMount ??= await _ephemeralMountForDir(path);
        cryptMount ??= await _ancestorCryptMountFor(path);
      }
      final dir = Directory(path);
      final pathExists = await dir.exists();
      // Bottom of switch off: Path only exists in encrypted view (not on disk) -- typically
      // "Browsing into an encrypted directory with a switch on -- turn off the switch -- reboot application restored that tab."
      // At this point, you can only get an empty list (the user thinks the file has been lost) using a generic list of directories.
      if (cryptMount == null && !pathExists) {
        cryptMount =
            _findCryptMountForBrowse(path) ??
            await _ancestorCryptMountFor(path);
      }
      if (cryptMount != null) {
        debugPrint('[Z3nF113] Loading encrypted directory via CryptVFS: $path');
        activeTab.currentPath = path;
        try {
          final lister = CryptDirectoryLister(cryptMount);
          final cryptEntries = await lister.listDirectory(
            path,
            showHidden: _showHiddenFiles,
          );

          final cryptFolders = <FileItemModel>[];
          final cryptFiles = <FileItemModel>[];

          for (final entry in cryptEntries) {
            final item = _cryptEntryToFileItem(entry);
            if (entry.isDirectory) {
              cryptFolders.add(item);
            } else {
              cryptFiles.add(item);
            }
          }

          final filteredCryptFiles = _filterType == FileFilterType.all
              ? cryptFiles
              : cryptFiles.where((e) => _matchesFilter(e.path)).toList();
          final filteredCryptFolders = (_filterType != FileFilterType.all && _hideFoldersInFilter)
              ? <FileItemModel>[]
              : cryptFolders;

          _sortList(filteredCryptFolders, path);
          _sortList(filteredCryptFiles, path);

          activeTab.currentFiles = [...filteredCryptFolders, ...filteredCryptFiles];
        } catch (cryptErr) {
          debugPrint('[Z3nF113] CryptVFS directory load failed: $cryptErr');
          // Pocket: By generic list of names (the worst is to show a ciphertext name).
          // You can't just empty it -- that would make the user think the file was deleted.
          try {
            activeTab.currentFiles = await _listPlainDirectory(path);
          } catch (_) {
            activeTab.currentFiles = [];
          }
        }
        activeTab.isLoading = false;
        _persistTabs();
        notifyListeners();
        return;
      }

      var plainLoaded = false;
      if (Platform.isWindows && (path == '/' || path == '\\')) {
        // Windows Virtual "This Computer" Root: Lists all plates and does not fall into Directory('/').
        activeTab.currentPath = '/';
        activeTab.currentFiles = await _listWindowsDrives();
        plainLoaded = true;
      } else if (pathExists) {
        activeTab.currentPath = path;
        activeTab.currentFiles = await _listPlainDirectory(path);
        plainLoaded = true;
      }
      // ─ --the fallback of the file system root directory `/` -- -- --- -- --— -- -- - -- -- — ---- --- — — ... -- -- ... -- -- - -- – —
      // Most ROMs do not allow app process readdir('/') (Dart IO to drop an anomaly).
      // Part of ROM also gives an empty list silently, in the form of "open" system root directory.
      // It's the same problem as Android/data: if you can't read an identity, give it to a shell.
      // Enable only the real root directory, and if no entry is given by Dart IO, the normal directory is not affected.
      if (path == '/' && (!plainLoaded || activeTab.currentFiles.isEmpty)) {
        final shellItems = await _listSystemRootViaShell();
        if (shellItems != null && shellItems.isNotEmpty) {
          debugPrint('[Z3nF113] system root listed via shell: ${shellItems.length} items');
          activeTab.currentPath = path;
          activeTab.currentFiles = shellItems;
        }
      }
    } catch (e) {
      debugPrint('Error loading directory: $e. Fallback to restricted mode.');
      // Auto fallback to restricted mode
      activeTab.isRestrictedMode = true;
      final status = await RootShizukuService.checkStatus();
      activeTab.isRootAvailable = status.isRootAvailable;
      // Primary branch: Shizuku has been authorized to take precedence over Root, avoiding useRootMode sticky Bug.
      if (status.isShizukuAvailable && status.shizukuPermissionGranted) {
        activeTab.useShizukuMode = true;
        activeTab.useRootMode = false;
        activeTab.needsPermission = false;
      } else if (status.isRootAvailable) {
        activeTab.useRootMode = true;
        activeTab.useShizukuMode = false;
        activeTab.needsPermission = false;
      } else {
        activeTab.needsPermission = true;
        activeTab.currentPath = path;
        activeTab.currentFiles = [];
        activeTab.isLoading = false;
        notifyListeners();
        return;
      }

      try {
        activeTab.currentPath = path;
        final items = await RootShizukuService.listFiles(path, useRoot: activeTab.useRootMode, showHiddenFiles: _showHiddenFiles);
        final folders = items.where((e) => e.isDirectory).toList();
        final files = items.where((e) => !e.isDirectory).toList();

        final filteredFiles = _filterType == FileFilterType.all
            ? files
            : files.where((e) => _matchesFilter(e.path)).toList();
        final filteredFolders = (_filterType != FileFilterType.all && _hideFoldersInFilter) ? <FileItemModel>[] : folders;

        _sortList(filteredFolders, path);
        _sortList(filteredFiles, path);
        activeTab.currentFiles = [...filteredFolders, ...filteredFiles];
      } catch (err) {
        debugPrint('Error loading restricted directory fallback: $err');
        activeTab.currentFiles = [];
      }
    }

    activeTab.isLoading = false;
    _persistTabs();
    notifyListeners();
  }

  void toggleSelection(String path) {
    if (selectedPaths.contains(path)) {
      selectedPaths.remove(path);
    } else {
      selectedPaths.add(path);
    }
    notifyListeners();
  }

  void selectAll() {
    selectedPaths.clear();
    selectedPaths.addAll(currentFiles.map((f) => f.path));
    notifyListeners();
  }

  void clearSelection() {
    selectedPaths.clear();
    notifyListeners();
  }

  Future<void> togglePinPath(String path) async {
    await PinService.togglePin(path);
    // - Must use activeTab.currentFiles (original list), not currentFiles getter
    // - The latter returns a copy of the filter under the encryption filter mode and sorts back to the filtered file.
    // Dumping away permanently from tab status (until loadDirectory is restored).
    final raw = activeTab.currentFiles;
    final folders = raw.where((e) => e.isDirectory).toList();
    final files = raw.where((e) => !e.isDirectory).toList();
    _sortList(folders, currentPath);
    _sortList(files, currentPath);
    activeTab.currentFiles = [...folders, ...files];
    notifyListeners();
  }

  void refreshDirectoryView() {
    final raw = activeTab.currentFiles;
    final folders = raw.where((e) => e.isDirectory).toList();
    final files = raw.where((e) => !e.isDirectory).toList();
    _sortList(folders, currentPath);
    _sortList(files, currentPath);
    activeTab.currentFiles = [...folders, ...files];
    notifyListeners();
  }

  /// Upload to the backstage after completion wait for server "finalize" (provisional-> target file)** unrenewed during
  /// directory**, finalised and rediscoverable.
  ///
  /// ** Core restoration (question 2 / question 3)**: Old logic calls [loadDirectoryForTab] refresh** visible
  /// directory**, which will store the openlist host's staging status (provisional file plus target file 0KB gradually growing)
  /// Exposure to User; CWD+LIST with the same `_ftpConnect` single connection for FTP
  /// Manually refreshed and launched in competition for the same connection causing CWD confusion or even retreat.
  ///
  /// New logic: Round `client.finalizeUpload()` (backstage LIST, without touching a visible directory) to judge whether the server is or is not
  /// Finalized;** only once [loadDirectoryForTab] reveals when ** finalisation is completed.
  /// Upload->Downboard is always seen as an "old directory" (or simply finished final directory), never seeing a middle state.
  //FTP single-connected high frequency LIST is eliminated.
  void scheduleRemoteRefreshAfterUpload(String dir, int? targetTabIndex, {String targetName = '', int expectedSize = 0}) {
    debugPrint('scheduleRemoteRefreshAfterUpload: start for $dir target=$targetTabIndex expectedSize=$expectedSize');
    unawaited(Future(() async {
      const maxAttempts = 120;
      const interval = Duration(milliseconds: 2000);
      int? idx;
      RemoteClient? client;

      void markPending(bool pending) {
        if (idx == null) return;
        if (pending) {
          (_pendingFinalizePaths[idx] ??= {}).add(dir);
        } else {
          _pendingFinalizePaths[idx]?.remove(dir);
          if (_pendingFinalizePaths[idx]?.isEmpty == true) {
            _pendingFinalizePaths.remove(idx);
          }
        }
      }

      try {
        for (int i = 0; i < maxAttempts; i++) {
          // Pasteing New / Operation Canceled -> Stop Chasing to avoid interference with new upload/ load
          if (_isPasting || _isOperationCancelled) {
            debugPrint('scheduleRemoteRefreshAfterUpload: stop (pasting=$_isPasting, cancelled=$_isOperationCancelled)');
            return;
          }
          // Position target remote tab: Priority for uploading target tabIndex, otherwise currentPath matches
          idx = (targetTabIndex != null &&
                  targetTabIndex >= 0 &&
                  targetTabIndex < _tabs.length &&
                  _tabs[targetTabIndex].isRemote)
              ? targetTabIndex
              : null;
          if (idx == null) {
            for (int t = 0; t < _tabs.length; t++) {
              if (_tabs[t].isRemote && _tabs[t].currentPath == dir) {
                idx = t;
                break;
              }
            }
          }
          if (idx == null) {
            debugPrint('scheduleRemoteRefreshAfterUpload: no remote tab for $dir, stop');
            return;
          }
          final tab = _tabs[idx];
          client = tab.remoteClient;
          if (client == null) {
            debugPrint('scheduleRemoteRefreshAfterUpload: no client for tab$idx, stop');
            return;
          }
          // Marking the tab/path is being finalized to inhibit visible directory refreshing (supplementary defense) of the same path.
          markPending(true);

          // The first round of immediate testing (without delay) will allow atomic uploads such as WebDAV/SMB/webpad to be finalized immediately.
          // Avoiding additional discovery delays; FTP/SFTP is generally not yet finalised on the openlist and will go into waiting.
          if (i > 0) {
            await Future.delayed(interval);
          }
          try {
            // Ask the server “Has it been finalized”,** do not update the Visible directory** (key repair points).
            final ok = await client.finalizeUpload(dir, targetName, expectedSize);
            if (ok) {
              // Finalization: Unmarking the feed and renovating the visible directory again (otherwise)
              // loadDirectory's pending defense will skip the necessary discovery.
              markPending(false);
              try {
                await loadDirectoryForTab(idx, dir, showLoading: false, clearCache: true, forceRefresh: true);
              } catch (e) {
                debugPrint('scheduleRemoteRefreshAfterUpload: final refresh error $e');
              }
              notifyListeners();
              debugPrint('scheduleRemoteRefreshAfterUpload: finalized after $i attempts, stop');
              return;
            }
            debugPrint('scheduleRemoteRefreshAfterUpload: attempt $i not finalized yet');
          } catch (e) {
            // finalizeUpload Internal LIST failure (network shaking/server busy) is normal and continues the next round
            debugPrint('scheduleRemoteRefreshAfterUpload: finalizeUpload error $e');
          }
        }
      // The maximum number of queries has not yet been finalized: one try to refresh and avoid UI remaining in its old state.
      // Cancel sending tags before refreshing, otherwise the loadDirectory defense will skip.
      markPending(false);
      if (idx != null && client != null) {
        try {
          await loadDirectoryForTab(idx, dir, showLoading: false, clearCache: true, forceRefresh: true);
          notifyListeners();
        } catch (_) {}
      }
      debugPrint('scheduleRemoteRefreshAfterUpload: maxAttempts reached');
      } finally {
        markPending(false);
      }
    }));
  }

  void copyFile(String path) {
    // Zip:// Entry allowed to enter clipboard (v2): paste by _pasteFileToTab-in zip
    // Append / unpressure to the real directory.
    if (path.startsWith('zip://')) {
      setClipboard([path], isCut: false);
      return;
    }
    if (currIsRemote) {
      if (currentFiles.isEmpty) {
        setClipboard([path], isCut: false);
        return;
      }
      final item = currentFiles.firstWhere(
        (f) => f.path == path,
        orElse: () => currentFiles.first,
      );
      if (item.remoteSource != null && activeTab.remoteConnection != null) {
        setRemoteClipboard([item.remoteSource!], isCut: false, connection: activeTab.remoteConnection!);
        return;
      }
    }
    setClipboard([path], isCut: false);
  }

  void cutFile(String path) {
    // Zip:// entry allows cutting (v2); virtual path in clipboard, removed from source zip after pasting successful.
    if (path.startsWith('zip://')) {
      setClipboard([path], isCut: true);
      return;
    }
    if (currIsRemote) {
      if (currentFiles.isEmpty) {
        setClipboard([path], isCut: true);
        return;
      }
      final item = currentFiles.firstWhere(
        (f) => f.path == path,
        orElse: () => currentFiles.first,
      );
      if (item.remoteSource != null && activeTab.remoteConnection != null) {
        setRemoteClipboard([item.remoteSource!], isCut: true, connection: activeTab.remoteConnection!);
        return;
      }
    }
    setClipboard([path], isCut: true);
  }

  void copySelected() {
    if (selectedPaths.isEmpty) return;
    // Zip://virtual path can be entered to clipboard (v2): multiple copying in zip view and streaming by source when pasted.
    if (selectedPaths.any((p) => p.startsWith('zip://'))) {
      setClipboard(selectedPaths.toList(), isCut: false);
      selectedPaths.clear();
      notifyListeners();
      return;
    }
    if (currIsRemote) {
      final items = currentFiles
          .where((f) => selectedPaths.contains(f.path))
          .where((f) => f.remoteSource != null)
          .map((f) => f.remoteSource!)
          .toList();
      if (items.isNotEmpty && activeTab.remoteConnection != null) {
        setRemoteClipboard(items, isCut: false, connection: activeTab.remoteConnection!);
        selectedPaths.clear();
        notifyListeners();
        return;
      }
    }
    setClipboard(selectedPaths.toList(), isCut: false);
    selectedPaths.clear();
    notifyListeners();
  }

  void cutSelected() {
    if (selectedPaths.isEmpty) return;
    // Zip:// Virtual Path Cutable (v2): Delete the corresponding entry from source zip after pasting successfully.
    if (selectedPaths.any((p) => p.startsWith('zip://'))) {
      setClipboard(selectedPaths.toList(), isCut: true);
      selectedPaths.clear();
      notifyListeners();
      return;
    }
    if (currIsRemote) {
      final items = currentFiles
          .where((f) => selectedPaths.contains(f.path))
          .where((f) => f.remoteSource != null)
          .map((f) => f.remoteSource!)
          .toList();
      if (items.isNotEmpty && activeTab.remoteConnection != null) {
        setRemoteClipboard(items, isCut: true, connection: activeTab.remoteConnection!);
        selectedPaths.clear();
        notifyListeners();
        return;
      }
    }
    setClipboard(selectedPaths.toList(), isCut: true);
    selectedPaths.clear();
    notifyListeners();
  }

  /// [toTrash] Following the existing default set up by the wastebin for null (delete confirmation window has been skipped)
  /// Behavior; non-null is based on the current window ticking state (tick = into wastebin, not tick = directly deleted).
  Future<void> deleteSelected({bool? toTrash}) async {
    if (selectedPaths.isEmpty) return;
    // Zip:// Entries (multiple selection in zip view): Walk Zip Rewrite Remove (v2).
    if (selectedPaths.any((p) => p.startsWith('zip://'))) {
      final zipPaths = selectedPaths.where((p) => p.startsWith('zip://')).toList();
      selectedPaths.clear();
      notifyListeners();
      await deleteZipEntries(zipPaths);
      return;
    }
    // Quick-delete path: eventually selectedPaths will be cleared and reserved for media list clippings.
    final deletedPaths = List<String>.from(selectedPaths);

    activeTab.isLoading = true;
    notifyListeners();

    try {
      if (activeTab.isRemote && activeTab.remoteClient != null) {
        final client = activeTab.remoteClient!;
        for (final path in selectedPaths) {
          final file = currentFiles.cast<FileItemModel?>().firstWhere(
            (f) => f?.path == path,
            orElse: () => null,
          );
          if (file == null) {
            debugPrint('Cannot delete $path: file not found in current list');
            continue;
          }
          final remotePath = file.remoteSource?.path ?? file.path;
          await client.delete(remotePath, file.isDirectory);
        }
      } else if (toTrash ?? RecycleBinService.isEnabled()) {
        for (final path in selectedPaths) {
          await RecycleBinService.moveToTrash(path, useRoot: useRootMode);
        }
      } else {
        for (final path in selectedPaths) {
          if (isRestrictedPath(path)) {
            await _deleteRestrictedItem(path);
          } else {
            final type = FileSystemEntity.typeSync(path);
            if (type == FileSystemEntityType.directory) {
              await Directory(path).delete(recursive: true);
            } else {
              await File(path).delete();
            }
          }
        }
      }
    } catch (e) {
      debugPrint('Error deleting selected files: $e');
      rethrow;
    } finally {
      // Make sure to clean the loading state when deleting failed, avoid UI being stuck
      selectedPaths.clear();
      activeTab.isLoading = false;
      notifyListeners();
    }

    await loadDirectory(currentPath, showLoading: false, clearCache: true);
    // Local multi-select and immediately notify the media list to crop and avoid the label page residual blank icon.
    if (!activeTab.isRemote && activeTab.remoteClient == null) {
      MediaProvider.instance?.pruneDeletedMediaPaths(deletedPaths);
    }
  }

  /// Paste "Activate Clipboard". Remove the task semanticly after pasting:
  /// Cut tasks always removed; copy jobs only when clearAfterPaste=true.
  Future<void> pasteFile(BuildContext context, {bool clearAfterPaste = true}) async {
    await _runPasteWithTaskRemoval(
      context,
      _activeTabIndex,
      clearAfterPaste: clearAfterPaste,
    );
  }

  Future<void> pasteFileToTab(BuildContext context, int targetTabIndex, {bool clearAfterPaste = true}) async {
    await _runPasteWithTaskRemoval(
      context,
      targetTabIndex,
      clearAfterPaste: clearAfterPaste,
    );
  }

  /// Paste specified tasks (multi-task clipboard: each task is independently pasted in the panel).
  /// [targetTabIndex] default paste to current activity tab.
  Future<void> pasteClipboardTask(
    BuildContext context, {
    required int taskIndex,
    bool clearAfterPaste = true,
    int? targetTabIndex,
  }) async {
    if (taskIndex < 0 || taskIndex >= _clipboardTasks.length) return;
    // Zip://target/source paste streams are processed in _pasteFileToTab (v2: support for writing archives).
    final task = _clipboardTasks[taskIndex];
    // Load active fields (paste links to read active fields)
    _loadTaskIntoActive(task);
    await _runPasteWithTaskRemoval(
      context,
      targetTabIndex ?? _activeTabIndex,
      clearAfterPaste: task.isCut ? true : clearAfterPaste,
      taskIndex: taskIndex,
    );
  }

  /// Uniform pasting packaging: _pasteFileToTab paste active clipboard and then remove task in semantic terms.
  /// [taskIndex] removes the task when supplied; otherwise deletes the latest task (activity task).
  Future<void> _runPasteWithTaskRemoval(
    BuildContext context,
    int targetTabIndex, {
    bool clearAfterPaste = true,
    int? taskIndex,
  }) async {
    final wasCut = _isCut;
    final effectiveClear = wasCut ? true : clearAfterPaste;
    await _pasteFileToTab(
      context,
      targetTabIndex,
      clearAfterPaste: effectiveClear,
    );
    // Cut tasks are always removed; copying jobs press clearAfterPaste to remove.
    if (wasCut || clearAfterPaste) {
      if (taskIndex != null) {
        removeClipboardTask(taskIndex);
      } else if (_clipboardTasks.isNotEmpty) {
        removeClipboardTask(_clipboardTasks.length - 1);
      }
    }
  }

  /// Displays the file transfer progress dialogue. Sets an initial profile value and avoids the dialog in the frame of the first reason
  /// progressNotifier to shut down immediately from null; _past method at the end of transfer
  ///finally, progressNotifier will be set to null and the dialogue box will be closed automatically.
  void _showTransferProgressDialog(BuildContext context) {
    progressNotifier.value = FileOperationProgress(
      totalFiles: 1,
      currentFileIndex: 0,
      currentFileName: 'Preparing...',
      percentage: 0.0,
      speedMBs: 0.0,
      eta: Duration.zero,
      totalBytes: 1,
      bytesProcessed: 0,
    );
    unawaited(FileOperationProgressDialog.show(context, this));
  }

  Future<void> _pasteFileToTab(BuildContext context, int targetTabIndex, {bool clearAfterPaste = true}) async {
    if (_clipboardPaths.isEmpty && !_isRemoteClipboard) return;
    if (targetTabIndex < 0 || targetTabIndex >= _tabs.length) return;

    final oldIndex = _activeTabIndex;
    _activeTabIndex = targetTabIndex;

    // --zip://Target (v2): paste archives (additional/moveable entries) and must block remote/encryption
    // Before the link -- zip view these marks may be residual values, and normal links use virtual paths as a path.
    // Real file system/remote path processing.
    if (activeTab.isZipView) {
      await _pasteIntoZipView(clearAfterPaste: clearAfterPaste);
      return;
    }

    // --zip://source (v2): archive entries are pasted to the real directory - first depress into the target directory
    // (cut successfully from source package), delete zip:// and continue with the normal link when mixed.
    if (_clipboardPaths.any((sp) => sp.startsWith('zip://'))) {
      final handledAll =
          await _pasteZipClipboardEntriesToRealDir(clearAfterPaste: clearAfterPaste);
      if (handledAll) return;
      _clipboardPaths.removeWhere((sp) => sp.startsWith('zip://'));
      if (_clipboardPaths.isEmpty) return;
    }

    // - Remote encryption directory internal copying/movement --
    // Target tab is a remote encryption directory with a backend code item and the target is the current encrypted directory, which must go.
    // cryptRemoteCopyOrMove (Move = Serviceend rename zero flow; Copy = ciphertext message secure download again)
    // . Can't go down the normal remote paste chain: that link puts cryptremote:// Virtual Root
    // Could not close temporary folder: %s
    if (activeTab.isCryptRemote &&
        activeTab.remoteClient != null &&
        _isRemoteClipboard) {
      final mount = CryptStreamServer.instance.findRemoteMount(activeTab.currentPath) ??
          await _buildRemoteMountForPath(activeTab.currentPath);
      if (mount != null) {
        // Clipboard contains a backend full text path to restore the virtual root prefix to a cryptremote:// virtual path
        final sourceVirtual = _remoteClipboardItems
            .map((it) => 'cryptremote://${mount.remoteConnId}|${it.path}')
            .toList();
        await cryptRemoteCopyOrMove(
          sourceVirtual,
          activeTab.currentPath,
          isCut: _isCut,
          context: context,
          // Bring directory tags: the source directory is no longer in currentFiles on the target page
          sourceIsDir: _remoteClipboardItems.map((it) => it.isDirectory).toList(),
        );
        if (clearAfterPaste) _clearActiveClipboard();
        return;
      }
    }

    // --Local Clipboard -> Remote Encryption Directory: Auto-Encrypted Upload --
    // (Encrypted source entry will be sent directly, without secondary encryption; explicit entries will encrypt file names together with encrypted content.)
    // It must stand in the way of normal uploading: that link will be written directly and by an explicit name into a encrypted directory.
    if (activeTab.isCryptRemote &&
        activeTab.remoteClient != null &&
        !_isRemoteClipboard) {
      await _pasteLocalToRemoteCrypt(context, clearAfterPaste);
      return;
    }

    // Mark if the target tab of this paste is remote and used in the final decision whether to restore activeTab.
    // Maintain active when remote upload/ paste completes target remote tab to avoid dual-window mode
    // The top address bar shows the path to form source (local) pane.
    final bool targetIsRemote = _tabs[targetTabIndex].isRemote;

    // --- Remote Encryption Directory ->Local: **Stamped password without automatic decryption**-
    //
    // The clipboard contains `FileItemModel.remoteSource` (the full backend message path + the code name).
    // So we're going straight down to the normal remote downloading branch: is it a "name and content or not?"
    // "Secure" files, consistent with bytes of entities on the service end.
    //
    // - "Breakside Decrypt" has been added here and has been rejected: copying/cutting is only for handling**,
    // Do not change the encryption status of a file. Please take the "decryption" from the menu.
    // (remote = `decryptRemoteInPlace`: Locally left explicit copy + service end for in situ change of specifications;
    // Local = `decryptInPlace`. Local encrypted files are copied to normal directory homogeneity, see
    // `_cryptAwareTransferFile`'s "ciphertext-Deleged Target" branch.

    // Save source directory path before clearing the clipboard for subsequent refreshing
    final String? savedSourcePath = _isCut && _clipboardPaths.isNotEmpty
        ? _clipboardPaths.first
        : null;

    try {
      if (_isRemoteClipboard) {
        // Remote clipboard paste to remote directory: download to local temporary directory and upload to target remote
        if (currIsRemote && activeTab.remoteClient != null) {
          _showTransferProgressDialog(context);
          await _pasteRemoteToRemote(context, clearAfterPaste);
        } else {
          _showTransferProgressDialog(context);
          await _pasteFromRemoteToLocal(context, clearAfterPaste);
        }
        return;
      }

      // Local clipboard paste to remote directory
      if (currIsRemote && activeTab.remoteClient != null) {
        _showTransferProgressDialog(context);
        await _pasteLocalToRemote(context, clearAfterPaste);
        return;
      }

      progressNotifier.backgroundMode = false;
      _isOperationCancelled = false;
      _isPasting = true;
      activeTab.isLoading = true;
      _showTransferProgressDialog(context);
      notifyListeners();

    // Only if the "target itself limited" or "source is a non-Android/data - obb system restricted path (e. g.)
    // shell copy/ move. Source: Android/{data, obb}
    // (FUSE restricted) And when the target is a normal directory, it must fall into the fine chain below: if this is stopped early, it will be possible to stop it.
    // useRootMode (go Shizuku), which will be reset to false after navigation to a normal directory
    // The bottom path has no permission, or direct abnormality), which results in "copying to other local directories for error" and below
    // The limited copying of fine fixes (statItem + file-by-file cp + progress) can never be performed.
    final legacyRestrictedPaste = isRestrictedPath(currentPath) ||
        _clipboardPaths.any((sp) => isRestrictedPath(sp) && !_isRestrictedAndroidPath(sp));
    if (legacyRestrictedPaste) {
      // Root priority parse execution mode (possibly reset tab mode after not relying on navigation)
      final legacyResolvedRoot = await _resolveBypassMode();
      // Pure SAF mode (no root/ no Shizuku) with target Android/{data, obb}: shell
      // (runCommand) There are no executable channels, and the original logic is activeTab.useRootMode=false
      // Unable to execute mv/cp. The target is usually authorized by the SAF tree on this device (browsing layer homogeneity).
      // Change SAF to write channel (DocumentsContract build/write files). /data etc. restricted path
      // The SAF tree is not authorized, does not enter this branch and maintains the original shell behavior.
      if (legacyResolvedRoot == null &&
          _isRestrictedAndroidPath(currentPath) &&
          await SafAndroidDataService.ensureTreeForPath(currentPath)) {
        await _pasteLocalIntoRestrictedViaSaf(context);
        if (clearAfterPaste) {
          _clearActiveClipboard();
        }
        activeTab.isLoading = false;
        await loadDirectory(currentPath, showLoading: false, clearCache: true);
        notifyListeners();
        return;
      }
      final legacyUseRoot = legacyResolvedRoot ?? activeTab.useRootMode;
      try {
        for (final srcPath in _clipboardPaths) {
          final name = p.basename(srcPath);
          final destPath = p.join(currentPath, name);
          if (_isCut) {
            await RootShizukuService.moveItem(srcPath, destPath, useRoot: legacyUseRoot);
          } else {
            await RootShizukuService.copyItem(srcPath, destPath, useRoot: legacyUseRoot);
          }
        }
        
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(_isCut ? L10n.of(context).msg05d3c93c : L10n.of(context).msgb7e3a1c2),
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      } catch (e) {
        debugPrint('Error pasting inside restricted directory: $e');
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(L10n.of(context).e1(e)),
              backgroundColor: Colors.redAccent,
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      } finally {
        // Clean progress dialogue and status
        progressNotifier.value = null;
        _isPasting = false;
      }
      if (clearAfterPaste) {
        _clearActiveClipboard();
      }
      activeTab.isLoading = false;
      await loadDirectory(currentPath, showLoading: false, clearCache: true);
      notifyListeners();
      return;
    }

    // Encryption perceptive paste: Any source or target is in an encrypted directory and goes crypt transport.
    // Note orientation semantics: ** Only "sent in an encrypted directory" will encrypt**; "encrypted file is written into a regular directory"
    // Move the password as it is, without automatically decrypting (see branch instructions for `_cryptAwareCopyOrMove`).
    // Neither direction produces an express output (temporary, explicit internal transient, i.e., deleted, over the configuration of heavily encrypted),
    // So there's no safe-deposit limiter.
    if (!currIsRemote && !activeTab.isRemote && !targetIsRemote) {
      final involvesCrypt = await _pasteInvolvesCrypt();
      if (involvesCrypt) {
        await _pasteCryptAware(context, clearAfterPaste);
        return;
      }
    }

    try {
      // 1. Calculate total size and gather all files
      int totalBytes = 0;
      final List<Map<String, dynamic>> itemsToProcess = [];

      // The restricted source (other applications of Android/data - obb files) is not visible at PLH1PH IO.
      // Change Root/Shizuku shell (circumstance of bottom /data/media/0 path consistent with browsing)
      bool? bypassUseRoot;
      // Android/ {data, bb} always preconstruct bypass mode when containing a restricted source: part of ROM
      // FUSE Layer for restricted file "Meta Data Visible, Content Read Blocked" (typeSync Normal but Copying)
      // The notFound condition for _nedsbypass is not recognized and still requires a shell.
      if (_clipboardPaths.any((sp) => _needsBypass(sp) || _isRestrictedAndroidPath(sp))) {
        bypassUseRoot = await _resolveBypassMode();
        if (bypassUseRoot == null) {
          // 1 Zero Width / '/./ 'Variant Channel (with browse "no direct access"), delete channel 4 homogeneity,
          // No root/Shizuku/SAF authorization required: Source-by-source detection to reach all batches
          final restrictedSources =
              _clipboardPaths.where(_isRestrictedAndroidPath).toList();
          var variantReady =
              restrictedSources.isNotEmpty &&
              restrictedSources.length == _clipboardPaths.length;
          if (variantReady) {
            for (final sp in restrictedSources) {
              if (await _typeViaNoAuthVariants(
                    stripRestrictedVariantMarkers(sp),
                  ) ==
                  null) {
                variantReady = false;
                break;
              }
            }
          }
          if (variantReady) {
            if (context.mounted) {
              await _pasteRestrictedAndroidViaVariants(
                context,
                clearAfterPaste: clearAfterPaste,
              );
            }
            return;
          }
          // 2 Variability (e.g., fixed kernel): Backsliding SAF tree permission to read the links.
          // Pure SAF mode (no root/ no Shizuku): Browse, remove and read through
          // ContentResolver completed; fine links above rely on shell (statItem/copyItem),
          // None available without Shizuku. Source-by-source preauthorisation (unauthorized bomb picker), all
          // SAF to read the links when ready.
          var safReady = true;
          for (final sp in restrictedSources) {
            if (!await SafAndroidDataService.ensureTreeForPath(sp)) {
              safReady = false;
              break;
            }
          }
          // Multi-selection actual same directory, mixed "limited + normal" sources will not appear; once it appears (or authorization denied)
          // Keep it wrong and keep the normal source out of the way.
          if (safReady && restrictedSources.length == _clipboardPaths.length) {
            await _pasteRestrictedAndroidViaSaf(
              context,
              clearAfterPaste: clearAfterPaste,
            );
            return;
          }
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(L10n.of(context)
                    .e1(Exception('Restricted source requires ROOT or Shizuku'))),
                backgroundColor: Colors.redAccent,
                behavior: SnackBarBehavior.floating,
              ),
            );
          }
          throw Exception('Restricted source requires ROOT or Shizuku');
        }
        // Pure Shizuku (no root) does not read other Android/{data, obb}
        // File Contents (FUSE for metadata only, bottom 0660 without permission) must pass SAF (ContentResolver)
        // Read. Make sure that authorization is obtained before copying, and avoid repeated firing of system selections on a file-by-file basis.
        // The old implementation uses hasAndroidDataAccess()/getAndroidObbTreeUri(), to determine whether "authorization" has been granted.
        // Implicit assumption: "There exists a Android/data authorization covering all packages" -- Android 11+
        // The root level can't be authorized. One tree only covers its own package directory, and that assumption is not valid.
        // Changed to precise pre-authorization (only Shizuku scenes) based on the package directory belonging to each restricted source.
        // Root mode shell can read and write directly and does not require SAF nor should it play the chooser)
        if (bypassUseRoot == false) {
          for (final sp in _clipboardPaths) {
            if (_isRestrictedAndroidPath(sp)) {
              await SafAndroidDataService.ensureTreeForPath(sp);
            }
          }
        }
      }

      // Conflict Resolution and Highlighting Targets (Advanced declaration: Cutting directory atom rename successful path also needs to be highlighted)
      ConflictResult? cachedResolution;
      final Set<String> skippedPaths = {};
      final List<String> finalTopLevelDestPaths = [];

      for (final srcPath in _clipboardPaths) {
        var type = FileSystemEntity.typeSync(srcPath);
        final isSameFolder = p.dirname(srcPath) == currentPath;

        if (isSameFolder && _isCut) {
          if (context.mounted) {
            await FileActionDialogs.showWarningDialog(
              context,
              title: L10n.of(context).msga45bac47,
              content: 'Cannot cut and paste a file into the same folder.',
            );
          }
          _clearActiveClipboard();
          activeTab.isLoading = false;
          notifyListeners();
          return;
        }

        // Restricted source: typeSync intercepted by FUSE back to notFound, determined by shell stat.
        // Note: some ROM on the FUSE Layer "Meta Data Visible, Content Read Blocked" - typeSync returns file,
        // lengthSync returns metadata size, but openRead read stream is empty (copy 0 bytes).
        // So as long as the Android path is restricted and bypass is available, you will be marked to walk shell cp.
        // Without copying through the Dart IO stream, a zero byte silence failure is avoided.
        FileItemModel? restrictedStat;
        final bool isRestrictedAndroid = bypassUseRoot != null && _isRestrictedAndroidPath(srcPath);
        if (type == FileSystemEntityType.notFound && isRestrictedAndroid) {
          restrictedStat = await RootShizukuService.statItem(srcPath, useRoot: bypassUseRoot);
          if (restrictedStat == null) continue; // Source has been deleted externally
          type = restrictedStat.isDirectory
              ? FileSystemEntityType.directory
              : FileSystemEntityType.file;
        } else if (isRestrictedAndroid && type != FileSystemEntityType.notFound) {
          // Metadata is visible but content may be blocked: get real size with shell stat (Dart lengthSync may also be stopped)
          restrictedStat = await RootShizukuService.statItem(srcPath, useRoot: bypassUseRoot);
        }

        if (type == FileSystemEntityType.file) {
          final file = File(srcPath);
          final size = restrictedStat?.size ?? file.lengthSync();
          totalBytes += size;

          String destPath = p.join(currentPath, p.basename(srcPath));
          if (isSameFolder && !_isCut) {
            destPath = _getCopyUniquePath(destPath, false);
          }

          itemsToProcess.add({
            'source': file,
            'destPath': destPath,
            'size': size,
            'isDir': false,
            if (isRestrictedAndroid) 'restricted': true,
          });
        } else if (type == FileSystemEntityType.directory) {
          final dir = Directory(srcPath);

          String topDestPath = p.join(currentPath, p.basename(srcPath));
          if (isSameFolder && !_isCut) {
            topDestPath = _getCopyUniquePath(topDestPath, true);
          }

          // Cut directory priority for whole directory atom rename (simultaneously finished, data zero risk):
          // Old Links "Impressed Subtree- > File Move-- < Deleted Source" will be used when the sub-tree count fails/incomplete
          // Silent delete of source, resulting in the loss of data from "target empty directory + original folder deleted"; and large
          // Directories + file-by-file moves are very slow. Rename is always possible when the target has no same name entry.
          // Cross-rolling (EXDEV) fails to get back down the coppy+delete link.
          if (_isCut &&
              FileSystemEntity.typeSync(topDestPath) ==
                  FileSystemEntityType.notFound) {
            try {
              await dir.rename(topDestPath);
              finalTopLevelDestPaths.add(topDestPath);
              continue;
            } catch (renameErr) {
              debugPrint(
                  'Dir atomic rename failed, fallback to copy+delete: '
                  '$renameErr');
            }
          }

          itemsToProcess.add({
            'source': dir,
            'destPath': topDestPath,
            'size': 0,
            'isDir': true,
            if (isRestrictedAndroid) 'restricted': true,
          });

          if (isRestrictedAndroid) {
            // Restricted directory: listSync intercepted by FUSE (or the metadata visible content stopped) collected by shell listFiles in retrospect
            await _collectRestrictedDir(
              srcPath, topDestPath, itemsToProcess, bypassUseRoot!,
              () => totalBytes, (v) => totalBytes = v,
            );
          } else {
            // Whole-subtree enumeration + per-file lengthSync run in an
            // isolate: on large directories this synchronous block used to
            // block the UI thread for 5s+ and trigger an ANR (issue #62).
            List<List<Object?>>? entries;
            Object? enumErr;
            try {
              entries = await _enumerateDirSubtreeInIsolate(srcPath, false);
              if (_isOperationCancelled) throw Exception('Cancelled');
            } catch (e) {
              enumErr = e;
              entries = null;
            }
            // Cut guard: if enumeration failed (isolate error) or returned
            // nothing while the source directory is in fact non-empty (walk
            // got a rejected listSync and returned an empty list), the subtree
            // is incomplete. Continuing would end with "empty destination +
            // deleted source", i.e. data loss. Abort the whole paste instead:
            // nothing is moved, the source is kept, the clipboard is kept, and
            // the user can retry.
            final bool subtreeIncomplete = entries == null ||
                (entries.isEmpty && _dirHasChildrenSync(srcPath));
            if (subtreeIncomplete) {
              debugPrint('Dir subtree enumerate incomplete '
                  '($srcPath): $enumErr');
              throw Exception(
                  'Directory enumerate failed, cut aborted to protect data');
            }
            for (final entry in entries) {
              final entityPath = entry[0] as String;
              final isDir = entry[1] as bool;
              final size = entry[2] as int;
              final relPath = p.relative(entityPath, from: srcPath);
              final destPath = p.join(topDestPath, relPath);
              itemsToProcess.add({
                'source': isDir ? Directory(entityPath) : File(entityPath),
                'destPath': destPath,
                'size': size,
                'isDir': isDir,
              });
              if (!isDir) totalBytes += size;
            }
          }
        }
      }

      // 2. Initialize progress tracking variables
      int bytesProcessed = 0;
      final stopwatch = Stopwatch()..start();
      final totalFiles = itemsToProcess.length;

      progressNotifier.value = FileOperationProgress(
        totalFiles: totalFiles,
        currentFileIndex: 1,
        currentFileName: 'Starting...',
        percentage: 0.0,
        speedMBs: 0.0,
        eta: Duration.zero,
        totalBytes: totalBytes > 0 ? totalBytes : 1,
        bytesProcessed: 0,
      );

      // 3. Process items sequentially
      for (int i = 0; i < itemsToProcess.length; i++) {
        if (_isOperationCancelled) {
          throw Exception('Cancelled');
        }

        final item = itemsToProcess[i];
        final source = item['source'];
        String destPath = item['destPath'];
        final int size = item['size'];
        final bool isDir = item['isDir'];

        final fileName = p.basename(source.path);
        // The current file has processed bytes (inner progress bar progress): each file is reset.
        int currentFileBytes = 0;

        // Check if this item is within a skipped directory tree
        bool isSkipped = false;
        for (final skipped in skippedPaths) {
          if (p.isWithin(skipped, destPath) || destPath == skipped) {
            isSkipped = true;
            break;
          }
        }

        if (isSkipped) {
          if (!isDir) {
            totalBytes -= size;
          }
          continue;
        }

        String finalDestPath = destPath;
        bool shouldProcess = true;

        // Check if there is a conflict
        final destExists = FileSystemEntity.typeSync(destPath) != FileSystemEntityType.notFound;
        if (destExists) {
          ConflictDialogResponse? response;
          ConflictResult? resolution = cachedResolution;

          if (resolution == null) {
            if (context.mounted) {
              response = await ConflictDialog.show(
                context,
                fileName: fileName,
                sourceFile: File(source.path),
                destFile: File(destPath),
              );

              if (response != null) {
                resolution = response.result;
                if (response.applyToAll &&
                    (resolution == ConflictResult.overwrite ||
                     resolution == ConflictResult.keepBoth ||
                     resolution == ConflictResult.skip)) {
                  cachedResolution = resolution;
                }
              } else {
                resolution = ConflictResult.cancel;
              }
            } else {
              resolution = ConflictResult.cancel;
            }
          }

          if (resolution == ConflictResult.cancel) {
            throw Exception('Cancelled');
          } else if (resolution == ConflictResult.skip) {
            shouldProcess = false;
            skippedPaths.add(destPath);
          } else if (resolution == ConflictResult.keepBoth) {
            finalDestPath = _getUniquePath(destPath, isDir);
            if (isDir) {
              _updateSubsequentDestPaths(itemsToProcess, i + 1, destPath, finalDestPath);
            }
          } else if (resolution == ConflictResult.rename) {
            final customName = response?.customName ?? fileName;
            finalDestPath = p.join(p.dirname(destPath), customName);
            finalDestPath = _getUniquePath(finalDestPath, isDir);
            if (isDir) {
              _updateSubsequentDestPaths(itemsToProcess, i + 1, destPath, finalDestPath);
            }
          } else if (resolution == ConflictResult.overwrite) {
            // Overwrite: we do nothing to the path. If it's a file, it will overwrite it.
            // If it's a folder, it will merge it.
          }
        }

        if (!shouldProcess) {
          if (!isDir) {
            totalBytes -= size;
          }
          continue;
        }

        final isTopLevel = _clipboardPaths.contains(source.path);
        if (isTopLevel) {
          finalTopLevelDestPaths.add(finalDestPath);
        }

        double basePercent = totalBytes > 0 ? (bytesProcessed / totalBytes) : (i / totalFiles);
        progressNotifier.value = FileOperationProgress(
          totalFiles: totalFiles,
          currentFileIndex: i + 1,
          currentFileName: fileName,
          percentage: basePercent,
          speedMBs: stopwatch.elapsedMilliseconds > 0 
              ? (bytesProcessed / (1024 * 1024)) / (stopwatch.elapsed.inMilliseconds / 1000.0)
              : 0.0,
          eta: Duration.zero,
          totalBytes: totalBytes > 0 ? totalBytes : 1,
          bytesProcessed: bytesProcessed,
          currentFileBytes: 0,
          currentFileTotal: size,
        );

        // Restricted sources (other applications Android/data - obb): Dart IO reading and writing has been intercepted by FUSE.
        // Reproduction/deletion of Root/Shizuku shell (cp/mv command, no block-by-block progress).
        // Move (cut) priority by FUSE path with atom mv (as with other file manager in the file system)
        // Verifyed workable) avoids copying when copy rm fails; mv failed (cross file)
        // System EXDEV et cetera)Copy+delete.
        if (item['restricted'] == true && bypassUseRoot != null) {
          final srcPath = source.path as String;
          final parentDir = Directory(p.dirname(finalDestPath));
          if (!parentDir.existsSync()) {
            await parentDir.create(recursive: true);
          }
          if (_isCut) {
            bool moved = false;
            try {
              await RootShizukuService.moveItem(srcPath, finalDestPath, useRoot: bypassUseRoot);
              moved = true;
            } catch (e) {
              debugPrint('Restricted moveItem failed, fallback copy+delete: $e');
            }
            if (!moved) {
              if (isDir) {
                final destDir = Directory(finalDestPath);
                if (!destDir.existsSync()) {
                  await destDir.create(recursive: true);
                }
              } else {
                await RootShizukuService.copyItem(srcPath, finalDestPath, useRoot: bypassUseRoot);
              }
              try {
                await RootShizukuService.deleteItem(srcPath, useRoot: bypassUseRoot);
              } catch (e) {
                debugPrint('Restricted source delete failed after cut: $e');
              }
            }
          } else {
            if (isDir) {
              final destDir = Directory(finalDestPath);
              if (!destDir.existsSync()) {
                await destDir.create(recursive: true);
              }
            } else {
              await RootShizukuService.copyItem(srcPath, finalDestPath, useRoot: bypassUseRoot);
            }
          }
          bytesProcessed += size;
          final elapsedSeconds = stopwatch.elapsed.inMilliseconds / 1000.0;
          final speed = elapsedSeconds > 0 ? (bytesProcessed / (1024 * 1024)) / elapsedSeconds : 0.0;
          progressNotifier.value = FileOperationProgress(
            totalFiles: totalFiles,
            currentFileIndex: i + 1,
            currentFileName: fileName,
            percentage: totalBytes > 0 ? (bytesProcessed / totalBytes) : (i / totalFiles),
            speedMBs: speed,
            eta: Duration.zero,
            totalBytes: totalBytes > 0 ? totalBytes : 1,
            bytesProcessed: bytesProcessed,
            currentFileBytes: size,
            currentFileTotal: size,
          );
          continue;
        }

        if (isDir) {
          final destDir = Directory(finalDestPath);
          if (!destDir.existsSync()) {
            await destDir.create(recursive: true);
          }
        } else {
          final parentDir = Directory(p.dirname(finalDestPath));
          if (!parentDir.existsSync()) {
            await parentDir.create(recursive: true);
          }

          final srcFile = source as File;
          final destFile = File(finalDestPath);

          if (_isCut) {
            try {
              if (destFile.existsSync()) {
                await destFile.delete();
              }
              await srcFile.rename(finalDestPath);
              bytesProcessed += size;
            } catch (_) {
              await _copyFileWithProgress(
                srcFile,
                destFile,
                onChunkCopied: (chunkSize) {
                  bytesProcessed += chunkSize;
                  currentFileBytes += chunkSize;
                  final elapsedSeconds = stopwatch.elapsed.inMilliseconds / 1000.0;
                  final speed = elapsedSeconds > 0 ? (bytesProcessed / (1024 * 1024)) / elapsedSeconds : 0.0;
                  final remainingBytes = totalBytes - bytesProcessed;
                  final etaSeconds = speed > 0 ? (remainingBytes / (1024 * 1024)) / speed : 0.0;

                  progressNotifier.value = FileOperationProgress(
                    totalFiles: totalFiles,
                    currentFileIndex: i + 1,
                    currentFileName: fileName,
                    percentage: totalBytes > 0 ? (bytesProcessed / totalBytes) : (i / totalFiles),
                    speedMBs: speed,
                    eta: Duration(seconds: etaSeconds.round()),
                    totalBytes: totalBytes > 0 ? totalBytes : 1,
                    bytesProcessed: bytesProcessed,
                    currentFileBytes: currentFileBytes,
                    currentFileTotal: size,
                  );
                },
              );
              // Restricted source protection: Dart IO will be copied when FUSE metadata are visible but content is stopped
              // 0 bytes file, verify size and retreat shell copyItem retry.
              await _verifyAndRetryRestrictedCopy(
                srcFile.path, finalDestPath, size, bypassUseRoot);
              // Failed to delete source file should not interrupt the entire cutout process (avoid copying of cutting + clipboard not disappear)
              try {
                await srcFile.delete();
              } catch (delErr) {
                debugPrint('Cut source file delete failed (already copied): $delErr');
              }
            }
          } else {
            await _copyFileWithProgress(
              srcFile,
              destFile,
              onChunkCopied: (chunkSize) {
                bytesProcessed += chunkSize;
                currentFileBytes += chunkSize;
                final elapsedSeconds = stopwatch.elapsed.inMilliseconds / 1000.0;
                final speed = elapsedSeconds > 0 ? (bytesProcessed / (1024 * 1024)) / elapsedSeconds : 0.0;
                final remainingBytes = totalBytes - bytesProcessed;
                final etaSeconds = speed > 0 ? (remainingBytes / (1024 * 1024)) / speed : 0.0;

                progressNotifier.value = FileOperationProgress(
                  totalFiles: totalFiles,
                  currentFileIndex: i + 1,
                  currentFileName: fileName,
                  percentage: totalBytes > 0 ? (bytesProcessed / totalBytes) : (i / totalFiles),
                  speedMBs: speed,
                  eta: Duration(seconds: etaSeconds.round()),
                  totalBytes: totalBytes > 0 ? totalBytes : 1,
                  bytesProcessed: bytesProcessed,
                  currentFileBytes: currentFileBytes,
                  currentFileTotal: size,
                );
              },
            );
            // Restricted source protection: Dart IO will be copied when FUSE metadata are visible but content is stopped
            // 0 bytes file, verify size and retreat shell copyItem retry.
            await _verifyAndRetryRestrictedCopy(
              srcFile.path, finalDestPath, size, bypassUseRoot);
          }
        }
      }

      if (_isCut) {
        // Source directory deletes error tolerance policy: individual failure should not interrupt the process.
        // Otherwise it will cause the cutting to be copied and the clipboard not automatically disappears.
        final cutSourcePaths = List<String>.from(_clipboardPaths);
        for (final srcPath in _clipboardPaths) {
          // Restricted source directory: Dart IO typeSync intercepted by FUSE to return to notFound and go shell rm
          if (bypassUseRoot != null && _needsBypass(srcPath)) {
            try {
              await RootShizukuService.deleteItem(srcPath, useRoot: bypassUseRoot);
            } catch (delErr) {
              debugPrint('Cut restricted source dir delete failed: $delErr');
            }
            continue;
          }
          final type = FileSystemEntity.typeSync(srcPath);
          if (type == FileSystemEntityType.directory) {
            final dir = Directory(srcPath);
            if (dir.existsSync()) {
              try {
                await dir.delete(recursive: true);
              } catch (delErr) {
                debugPrint('Cut source dir delete failed (already copied): $delErr');
              }
            }
          }
        }
        // Cut media lists as soon as they are finished and prevent the files that have been removed from category pages
        MediaProvider.instance?.pruneDeletedMediaPaths(cutSourcePaths);
      }

      if (_isCut && _sourceArchiveForCut != null && _internalSourcePathsForCut != null) {
        try {
          await ArchiveService.deleteItemsFromArchive(
            archivePath: _sourceArchiveForCut!,
            internalPathsToDelete: _internalSourcePathsForCut!,
          );
        } catch (delErr) {
          debugPrint('Cut archive item delete failed: $delErr');
        }
      }

      if (clearAfterPaste) {
        _clearActiveClipboard();
      }
      
      _highlightedPaths.clear();
      _highlightedPaths.addAll(finalTopLevelDestPaths);
      _shouldScrollToHighlight = true;

      Timer(const Duration(milliseconds: 2000), () {
        bool changed = false;
        for (final path in finalTopLevelDestPaths) {
          if (_highlightedPaths.remove(path)) {
            changed = true;
          }
        }
        if (changed) {
          notifyListeners();
        }
      });

    } catch (e) {
      debugPrint('Error pasting file: $e');
      // User-visible failure feedback: previously only debugPrint, none at UI when cutting/ copying failed
      // Hint (no user can know that the operation is not complete). Cancel action to remain silent.
      final isCancelled = e.toString().contains('Cancelled');
      if (!isCancelled && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).e1(e)),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      progressNotifier.value = null;
      activeTab.isLoading = false;
      _isPasting = false;
      // Remove 500 ms from hard delay and refresh as soon as the file is copied (file system down)
      await loadDirectory(currentPath, showLoading: false, clearCache: true);
      // Refresh local source directory if cutting operation
      final sourceDir = savedSourcePath != null ? p.dirname(savedSourcePath) : null;
      if (sourceDir != null && sourceDir != currentPath) {
        for (int i = 0; i < _tabs.length; i++) {
          if (!_tabs[i].isRemote && _tabs[i].currentPath == sourceDir) {
            await loadDirectoryForTab(i, sourceDir, showLoading: false, clearCache: true);
            break;
          }
        }
      }
      notifyListeners();
    }
  } finally {
    // Maintain activeTab at target remote pane after remote pasting/uploading has been completed
    // Aligns with the currently viewed remote window. Local pasting restores the original activeTab.
    if (!targetIsRemote) {
      _activeTabIndex = oldIndex;
    }
  }
}

// - Unauthorized direct access (variant) and pure SAF mode (no root/ no Shizuku) paste links to restricted directory -
//
// Background I (variant channel, _pasteRestricted Android ViaVariants):
// Case-fold ignores zero wide characters (U+200B), FUSE access control for /Android/ {data, obb}
// Dart IO is used to read directly the path of a variable that matches the path string and injects it with zero width (or '/.' component).
// Here it is refilled in a visible way: without any authorization, with browsing/deleting the same source.
//
// Background II (SAF channel,_pasteRestrictedAndroidViaSaf): Variable equipment (if already)
// On Android/data/<Backname> directory tree, after the user has been authorized by the System Selector
// Both (original listDirectory) and deletion (File.delete/ Zero-wide variant channel) are feasible, but copy/
// Cut the previous hard-demand root/Shizuku - only shell (statItem/copyItem) is connected to the reading link.
// Could not close temporary folder: %s
// (downloadPathViaSaf, Equivalent openInputStream/openFileDescriptor-> Falling,
// The file/directorate is eaten and returned, and the object of the faller is always a normal directory (or in an authorized tree) with the usual
// Copy the common Dart IO wrote that when there is root/ Shizuku, priority is given to using the original fine link without going through it.

  /// Restricted source "unauthorized direct access" variant detection: zero-wide variant +/. / ' returns any accessible variant
  /// Type; all unattainable returns null. co-source of 34 channels with multilevel policy for browsing layers.
  /// [cleanPath] must be a standard path for decoupled mutant marks.
  Future<FileSystemEntityType?> _typeViaNoAuthVariants(String cleanPath) async {
    final t = await typeViaRestrictedVariants(cleanPath);
    if (t != null) return t;
    final dot = _androidDotVariantPath(cleanPath);
    if (dot == null) return null;
    try {
      final t2 = FileSystemEntity.typeSync(dot);
      if (t2 != FileSystemEntityType.notFound) return t2;
    } catch (_) {}
    return null;
  }

  /// Copy restricted entries to normal [destPath] (file/ directory) via the Unauthorized Direct Visitor Channel
  /// All Eat, Directory Reverse. Try the zero-wide variant ([tryCopyTreeViaRestrictedVariants] already available)
  /// Recursively realized, retry '/./'Variant. Any channel returns successfully.
  Future<bool> _copyRestrictedViaNoAuthVariants(
      String srcPath, String destPath) async {
    if (await tryCopyTreeViaRestrictedVariants(srcPath, destPath)) return true;
    final dot = _androidDotVariantPath(srcPath);
    if (dot == null) return false;
    try {
      final t = FileSystemEntity.typeSync(dot);
      if (t == FileSystemEntityType.notFound) return false;
      if (t == FileSystemEntityType.directory) {
        await _copyDirViaDartIo(Directory(dot), Directory(destPath));
      } else {
        await File(dot).copy(destPath);
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Reciprocal copy of directory under variant path: list() returns a sub-path with variable prefix, reversible
  /// Same channel (Dart IO no longer touches clean paths).
  Future<void> _copyDirViaDartIo(Directory src, Directory dest) async {
    if (!dest.existsSync()) {
      dest.createSync(recursive: true);
    }
    await for (final entity in src.list(followLinks: false)) {
      final name = entity.path.split('/').last;
      final target = '${dest.path}/$name';
      if (entity is Directory) {
        await _copyDirViaDartIo(entity, Directory(target));
      } else if (entity is File) {
        await entity.copy(target);
      }
    }
  }

  /// Place Android/{data, obb} restricted source (caller has ensured that the clipboard is all restricted source by source)
  /// [_typeViaNoAuthVariants] available) copying/ cutting to the current normal directory - zero width / '/. /'
  /// Variant channel,** no root/Shizuku/SAF ** (and browse level "no direct access" ,
  /// Delete Channel 4 homogeneity, i.e. copying/cutting the channel actually relied on before v3.5.8)
  /// Progress dialog/loading created and cleared by [_pasteFileToTab] (this method)
  /// Call in its inner try, where the outer layer finishes a new target/source directory and state reset)
  /// Here only updates the transmission progress. Cutting and reusing [_deleteRestrictedItem].
  Future<void> _pasteRestrictedAndroidViaVariants(
    BuildContext context, {
    required bool clearAfterPaste,
  }) async {
    final cutSources =
        _isCut ? List<String>.from(_clipboardPaths) : const <String>[];
    final List<String> finalTopLevelDestPaths = [];
    Object? failure;
    bool cancelled = false;
    final total = _clipboardPaths.length;
    for (int i = 0; i < total; i++) {
      final srcPath = stripRestrictedVariantMarkers(_clipboardPaths[i]);
      if (_isOperationCancelled) {
        cancelled = true;
        break;
      }
      final name = p.basename(srcPath);

      // The variant channel is not echoed block by block, by entry thrust (similar to shell cp/mv links).
      progressNotifier.value = FileOperationProgress(
        totalFiles: total,
        currentFileIndex: i + 1,
        currentFileName: name,
        percentage: total > 0 ? i / total : 0,
        speedMBs: 0.0,
        eta: Duration.zero,
        totalBytes: 1,
        bytesProcessed: 0,
      );

      try {
        String destPath = p.join(currentPath, name);
        final destType = FileSystemEntity.typeSync(destPath);
        if (destType != FileSystemEntityType.notFound) {
          // Conflict syntax is consistent with the main link: play same name dialogue box. Source limit stat is not available,
          // The type of concession for keepBoth/rename is determined by the entry for which the target exists.
          ConflictDialogResponse? response;
          if (context.mounted) {
            response = await ConflictDialog.show(
              context,
              fileName: name,
              sourceFile: File(srcPath),
              destFile: File(destPath),
            );
          }
          final resolution = response?.result ?? ConflictResult.cancel;
          if (resolution == ConflictResult.cancel) {
            cancelled = true; // Consistency with main link: unwieldy clipboard removed to facilitate retry
            break;
          } else if (resolution == ConflictResult.skip) {
            continue;
          } else if (resolution == ConflictResult.keepBoth) {
            destPath = _getUniquePath(
                destPath, destType == FileSystemEntityType.directory);
          } else if (resolution == ConflictResult.rename) {
            final customName = response?.customName ?? name;
            destPath = _getUniquePath(
              p.join(p.dirname(destPath), customName),
              destType == FileSystemEntityType.directory,
            );
          }
          // Overwrite: Direct Disk (File.copy Intersection / Directory Merge).
        }

        final ok = await _copyRestrictedViaNoAuthVariants(srcPath, destPath);
        if (!ok) {
          throw Exception('Variant copy failed: $srcPath -> $destPath');
        }
        finalTopLevelDestPaths.add(destPath);
        if (_isCut) {
          // Cut-out ends: delete restricted sources. Reuse delete links (shell - > direct delete - ~ variant).
          // User monitors that "deletable" devices are available on the link; failure does not interrupt (avoid cutting changes)
          // Copy and clipboard not disappear) only logs.
          try {
            await _deleteRestrictedItem(srcPath);
          } catch (delErr) {
            debugPrint('[Z3nF113] Variant cut source deletion failed (copy succeeded): $delErr');
          }
        }
      } catch (e) {
        failure = e;
        break; // Consistency with established restricted links: individual failed to terminate remaining entries
      }
    }

    if (cutSources.isNotEmpty) {
      MediaProvider.instance?.pruneDeletedMediaPaths(cutSources);
    }
    if (failure != null && !cancelled) {
      debugPrint('[Z3nF113] Variant restricted paste failed: $failure');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).e1(failure)),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      // Failed is returned: sent to the outer layer finally cleanup progress and refresh target/source directory.
      return;
    }

    if (clearAfterPaste && !cancelled) {
      _clearActiveClipboard();
    }
    _highlightedPaths.clear();
    _highlightedPaths.addAll(finalTopLevelDestPaths);
    _shouldScrollToHighlight = true;
  }

  /// Place Android/{data, obb} restricted source (caller has ensured that the SAF tree is ready and clipboards are all restricted)
  /// Copy/ Cut to the current normal directory. Progress dialog/loading created and cleaned by
  /// [_pasteFileToTab] Unifiedly responsible (this method is called in its inner tri, outer layer
  /// Refresh target/ source directory and state reset, here only update transmission progress. Cut-end recovery and delete links
  /// Perfectly consistent [_deleteRestrictedItem].
  Future<void> _pasteRestrictedAndroidViaSaf(
    BuildContext context, {
    required bool clearAfterPaste,
  }) async {
    final cutSources = _isCut ? List<String>.from(_clipboardPaths) : const <String>[];
    final List<String> finalTopLevelDestPaths = [];
    Object? failure;
    bool cancelled = false;
    final total = _clipboardPaths.length;
    for (int i = 0; i < total; i++) {
      final srcPath = stripRestrictedVariantMarkers(_clipboardPaths[i]);
      if (_isOperationCancelled) {
        cancelled = true;
        break;
      }
      final name = p.basename(srcPath);

      // SAF Read no block-by-block callback by entry thrust (similar to shell cp/mv links).
      progressNotifier.value = FileOperationProgress(
        totalFiles: total,
        currentFileIndex: i + 1,
        currentFileName: name,
        percentage: total > 0 ? i / total : 0,
        speedMBs: 0.0,
        eta: Duration.zero,
        totalBytes: 1,
        bytesProcessed: 0,
      );

      try {
        String destPath = p.join(currentPath, name);
        final destType = FileSystemEntity.typeSync(destPath);
        if (destType != FileSystemEntityType.notFound) {
          // Conflict syntax is consistent with the main link: play same name dialogue box. Source limit stat is not available,
          // The type of concession for keepBoth/rename is determined by the entry for which the target exists.
          ConflictDialogResponse? response;
          if (context.mounted) {
            response = await ConflictDialog.show(
              context,
              fileName: name,
              sourceFile: File(srcPath),
              destFile: File(destPath),
            );
          }
          final resolution = response?.result ?? ConflictResult.cancel;
          if (resolution == ConflictResult.cancel) {
            cancelled = true; // Consistency with main link: unwieldy clipboard removed to facilitate retry
            break;
          } else if (resolution == ConflictResult.skip) {
            continue;
          } else if (resolution == ConflictResult.keepBoth) {
            destPath = _getUniquePath(destPath, destType == FileSystemEntityType.directory);
          } else if (resolution == ConflictResult.rename) {
            final customName = response?.customName ?? name;
            destPath = _getUniquePath(
              p.join(p.dirname(destPath), customName),
              destType == FileSystemEntityType.directory,
            );
          }
          // Overwrite: Direct Disk (original FileOutputStream cut-off / directory merge)
        }

        // SAF Read Channel: File Direct Copy Bytes, Directory Original Reciprocal Tree Falling Disk (with empty directory).
        final ok = await SafAndroidDataService.downloadPathViaSaf(srcPath, destPath);
        if (!ok) {
          throw Exception('SAF copy failed: $srcPath -> $destPath');
        }
        finalTopLevelDestPaths.add(destPath);
        if (_isCut) {
          // Cut-out ends: delete restricted sources. Reuse delete links (shell - > direct delete - ~ variant).
          // User monitors that "deletable" devices are available on the link; failure does not interrupt (avoid cutting changes)
          // Copy and clipboard not disappear) only logs.
          try {
            await _deleteRestrictedItem(srcPath);
          } catch (delErr) {
            debugPrint('[Z3nF113] SAF cut source deletion failed (copy succeeded): $delErr');
          }
        }
      } catch (e) {
        failure = e;
        break; // Consistency with established restricted links: individual failed to terminate remaining entries
      }
    }

    if (cutSources.isNotEmpty) {
      MediaProvider.instance?.pruneDeletedMediaPaths(cutSources);
    }
    if (failure != null && !cancelled) {
      debugPrint('[Z3nF113] SAF restricted paste failed: $failure');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).e1(failure)),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      // Failed is returned: sent to the outer layer finally cleanup progress and refresh target/source directory.
      return;
    }

    if (clearAfterPaste && !cancelled) {
      _clearActiveClipboard();
    }
    _highlightedPaths.clear();
    _highlightedPaths.addAll(finalTopLevelDestPaths);
    _shouldScrollToHighlight = true;
  }

  /// Pure SAF mode: Write normal clipboard entries to a restricted target directory (Android/{data, obb}
  /// Caller has ensured tree authorization) . File = Same name detection->SAF delete-> upload; directory = same name directory merged /
  /// whole tree written after delete of non-dir name. Delete normal source when cut successfully (failed uninterrupted).
  Future<void> _pasteLocalIntoRestrictedViaSaf(BuildContext context) async {
    try {
      final cutSources = _isCut ? List<String>.from(_clipboardPaths) : const <String>[];
      // A snapshot of the same name of the target layer is taken only once (for semantic detection) and the substrates are collected within their respective ranges.
      List<FileItemModel>? existingInDest = await _safListRestrictedDir(currentPath);
      for (final rawSrc in _clipboardPaths) {
        final srcPath = stripRestrictedVariantMarkers(rawSrc);
        final name = p.basename(srcPath);
        final destPath = p.join(currentPath, name);
        final t = FileSystemEntity.typeSync(srcPath);
        if (t == FileSystemEntityType.directory) {
          if (!await _safWriteTreeIntoRestricted(srcPath, destPath)) {
            throw Exception('SAF write failed: $srcPath -> $destPath');
          }
        } else {
          // Overwrite synonyms are consistent with shell cp: same name is deleted (SAF createDocument met by the same name)
          // The name "name (1)" will automatically be changed and the old entry has to be cleared before writing.
          if (existingInDest != null && existingInDest.any((it) => it.name == name)) {
            await SafAndroidDataService.deleteViaSaf(destPath);
          }
          if (!await SafAndroidDataService.uploadFileViaSaf(srcPath, currentPath, name)) {
            throw Exception('SAF write failed: $srcPath -> $destPath');
          }
        }
      }
      for (final srcPath in cutSources) {
        try {
          final st = FileSystemEntity.typeSync(srcPath);
          if (st == FileSystemEntityType.directory) {
            await Directory(srcPath).delete(recursive: true);
          } else if (st != FileSystemEntityType.notFound) {
            await File(srcPath).delete();
          }
        } catch (e) {
          debugPrint('[Z3nF113] Failed to delete normal source after SAF write to restricted directory: $e');
        }
      }
      if (cutSources.isNotEmpty) {
        MediaProvider.instance?.pruneDeletedMediaPaths(cutSources);
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(_isCut ? L10n.of(context).msg05d3c93c : L10n.of(context).msgb7e3a1c2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      debugPrint('Error pasting into restricted dir via SAF: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).e1(e)),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      progressNotifier.value = null;
      _isPasting = false;
    }
  }

  /// Insert normal directory [srcDir] whole tree into restricted target directory [restrictedDestDir] (in-tree) by SAF.
  /// The target same name directory exists and is combined; the same non-dir is deleted before being constructed (fallback synonym).
  /// Failed to return false.SAF createDocument with the same name "name (1)", so each layer
  /// First take a snapshot of the same name and clean up old entries before they're covered.
  Future<bool> _safWriteTreeIntoRestricted(String srcDir, String restrictedDestDir) async {
    try {
      final existing = await _safListRestrictedDir(p.dirname(restrictedDestDir));
      final destName = p.basename(restrictedDestDir);
      final sameNameDir =
          existing?.any((it) => it.name == destName && it.isDirectory) ?? false;
      final sameNameOther =
          existing?.any((it) => it.name == destName && !it.isDirectory) ?? false;
      if (sameNameOther) {
        await SafAndroidDataService.deleteViaSaf(restrictedDestDir);
      }
      if (!sameNameDir) {
        if (!await SafAndroidDataService.createFolderViaSaf(
            p.dirname(restrictedDestDir), destName)) {
          return false;
        }
      }
      // Screenshots with same name on this layer: Clear old entries before overwrite files.
      final childExisting = await _safListRestrictedDir(restrictedDestDir);
      for (final entity in Directory(srcDir).listSync(followLinks: false)) {
        final name = p.basename(entity.path);
        if (entity is Directory) {
          if (!await _safWriteTreeIntoRestricted(entity.path, p.join(restrictedDestDir, name))) {
            return false;
          }
        } else if (entity is File) {
          if (childExisting != null && childExisting.any((it) => it.name == name)) {
            await SafAndroidDataService.deleteViaSaf(p.join(restrictedDestDir, name));
          }
          if (!await SafAndroidDataService.uploadFileViaSaf(entity.path, restrictedDestDir, name)) {
            return false;
          }
        }
      }
      return true;
    } catch (e) {
      debugPrint('[Z3nF113] SAF restricted-directory tree write failed: $e');
      return false;
    }
  }

  /// Listed by SAF the contents of a restricted directory (Android/{data, obb}; failed to return null.
  /// [restrictedDir] is the User Visible Standard Path (/storage/emulated/0/Android/...).
  /// Differentiation from [_trySafAccess]: hidden files are always listed (override detection of entries that do not leave a name out),
  /// And don't do extra semantic "unauthorized return non-null."
  Future<List<FileItemModel>?> _safListRestrictedDir(String restrictedDir) async {
    var rel = restrictedDir.replaceAll(RegExp(r'/+'), '/');
    const root = '/storage/emulated/0/';
    if (!rel.startsWith(root)) return null;
    rel = rel.substring(root.length);
    final isObb = rel.startsWith('Android/obb');
    final marker = isObb ? 'Android/obb' : 'Android/data';
    if (!rel.startsWith(marker)) return null;
    final sub = rel.substring(marker.length).replaceAll(RegExp(r'^/+'), '');
    return SafAndroidDataService.listAndroidDataSubDirViaSAF(
      sub,
      showHiddenFiles: true,
      isObb: isObb,
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Paste name conflicts (local - remote unified processing)
  // ─────────────────────────────────────────────────────────────────────────

  /// Remote entry - > Conflict window information.
  ///
  /// Partial protocol/service end (openlist, some WebDAV realized) returns unknown mtime 0 to epoch,
  /// Directly shows that it will become "1970-01-01" and be more honest with **unknown ** (window display `-`).
  ConflictFileInfo _conflictInfoFromRemote(RemoteFileItem item) => ConflictFileInfo(
        size: item.size >= 0 ? item.size : null,
        modified:
            item.modified.millisecondsSinceEpoch > 0 ? item.modified : null,
      );

  /// The target remote directory has an entry name - > Size/Time as a rename determination and window information source.
  ///
  /// old implementation only `activeTab.currentFiles` (**page cache**): directory not loaded, list expired
  /// (New, unrenewed after last transfer, modified by another client) No rename - > silent overlay or again
  /// Write a copy, the user sees "No window, created another"; and the window doesn't get remote entry information.
  /// `File('')` - > Size `0 B`, Time `1970-01-01`.
  ///
  /// So here's a real LIST** for each target directory.
  /// Request, and the orders of these agreements were co-ordinated by the client; LIST failed to return the page cache.
  ///
  /// - Exceptions: Remote**encrypted** directory (`cryptremote`) `currentPath` is a virtual path with bottom level
  /// remote client LIST can't get a decrypted name (only code names / directly wrong), while the tab
  /// Page cache contains the name of the display after decrypting -- exactly the name that is required, so this type of directory is used directly on the page
  /// Cache, do not send this LIST.
  Future<Map<String, ConflictFileInfo>> _remoteEntriesForConflict(
    RemoteClient client,
    String dirPath,
    Map<String, Map<String, ConflictFileInfo>> cache,
  ) async {
    final cached = cache[dirPath];
    if (cached != null) return cached;

    Map<String, ConflictFileInfo>? fromPageCache() {
      if (!(activeTab.isRemote && activeTab.currentPath == dirPath)) return null;
      return {
        for (final f in activeTab.currentFiles)
          f.name: ConflictFileInfo(
            size: f.size,
            modified:
                f.modified.millisecondsSinceEpoch > 0 ? f.modified : null,
          ),
      };
    }

    Map<String, ConflictFileInfo> entries;
    final pageCache = fromPageCache();
    if (activeTab.isCryptRemote && pageCache != null) {
      entries = pageCache;
    } else {
      try {
        final items = await client.listDirectory(dirPath, forceRefresh: true);
        entries = {for (final e in items) e.name: _conflictInfoFromRemote(e)};
      } catch (e) {
        debugPrint('[Z3nF113] Conflict detection directory listing failed $dirPath: $e');
        entries = pageCache ?? <String, ConflictFileInfo>{};
      }
    }
    cache[dirPath] = entries;
    return entries;
  }

  // Target directory name heavy/unique: [uniqueNameAgainst] for `lib/core/utils.dart`
  // (from public function to single measure; local/remote paste links shared together) .

  /// Harmonized handling of conflict by pasting a name (local - local remote / remote - local remote shared).
  ///
  /// Return value:
  /// - `null` - > User selects "Close Paste" and the caller should interrupt the entire pasting;
  /// - `shouldProcess == false`-> " Skipping" this article;
  /// - Otherwise use returned `destPath` to continue transmission (with "Retain both / Rename" applied).
  ///
  /// [resolution] is the ultimate effective strategy (overwrite in non-conflict) for "cut with server
  /// Serviceend rename "the branch will determine whether the existing target needs to be deleted first.
  ///
  /// [destExists] must be determined by the caller in a manner that is **trusted**: local target used
  /// `FileSystemEntity.typeSync`, remote target real with [_remoteEntriesForConflict]
  /// LIST result -- don't ever use this as the only basis in the page list.
  ///
  /// [sourceInfo]/[destInfo] for remote side (no local path): either to local path stat,
  //`-`.
  Future<({String destPath, bool shouldProcess, ConflictResult resolution})?>
      _resolveTransferConflict({
    required BuildContext context,
    required String fileName,
    required String destPath,
    required bool destExists,
    File? sourceFile,
    File? destFile,
    ConflictFileInfo? sourceInfo,
    ConflictFileInfo? destInfo,
    ConflictResult? cachedResolution,
    void Function(ConflictResult resolution)? onApplyToAll,
    required String Function(String desiredName) uniquePathFor,
  }) async {
    if (!destExists) {
      return (
        destPath: destPath,
        shouldProcess: true,
        resolution: ConflictResult.overwrite,
      );
    }
    var resolution = cachedResolution;
    ConflictDialogResponse? response;
    if (resolution == null) {
      if (!context.mounted) return null;
      response = await ConflictDialog.show(
        context,
        fileName: fileName,
        sourceFile: sourceFile ?? File(''),
        destFile: destFile ?? File(''),
        sourceInfo: sourceInfo,
        destInfo: destInfo,
      );
      if (response == null) return null;
      resolution = response.result;
      if (resolution == ConflictResult.cancel) return null;
      if (response.applyToAll &&
          (resolution == ConflictResult.overwrite ||
              resolution == ConflictResult.keepBoth ||
              resolution == ConflictResult.skip)) {
        onApplyToAll?.call(resolution);
      }
    }
    switch (resolution) {
      case ConflictResult.cancel:
        return null;
      case ConflictResult.skip:
        return (
          destPath: destPath,
          shouldProcess: false,
          resolution: resolution,
        );
      case ConflictResult.keepBoth:
        return (
          destPath: uniquePathFor(fileName),
          shouldProcess: true,
          resolution: resolution,
        );
      case ConflictResult.rename:
        final customName = response?.customName;
        final desired =
            (customName == null || customName.isEmpty) ? fileName : customName;
        // Injection: A user in a conflict dialogue may enter a name containing '/', and a direct join will spell
        // Embedded path, build the middle directory on download. Clean it up as a single section before participating in the uniqueness.
        final safeDesired = sanitizeFileName(desired) ?? fileName;
        return (
          destPath: uniquePathFor(safeDesired),
          shouldProcess: true,
          resolution: resolution,
        );
      case ConflictResult.overwrite:
        return (
          destPath: destPath,
          shouldProcess: true,
          resolution: resolution,
        );
    }
  }

  Future<void> _pasteFromRemoteToLocal(BuildContext context, bool clearAfterPaste) async {
    final conn = _remoteClipboardConnection;
    if (conn == null) {
      progressNotifier.value = null;
      return;
    }

    // _clearActiveClipboard() will empty _isCut/_remoteClipboardItes in final
    // Cut source information for refreshing the source directory after completion.
    final bool remoteWasCut = _isCut;
    final NetworkConnectionModel? remoteSourceConn = _remoteClipboardConnection;
    final String remoteSourceDir = _remoteClipboardItems.isNotEmpty
        ? p.dirname(_remoteClipboardItems.first.path)
        : '/';

    // Assue #83: Backstage transmission must revert to the authority plant (including SOCKS5 proxy settings).
    // Before this hand-roll constructs the client, 5 fields have been lost
    // Proxy normal. GET/PUT directly timed out; conversion to a plant that at the same time localizes type is more accurate than mismatches.
    RemoteClient? client;
    try {
      client = createRemoteClient(conn);
    } catch (e) {
      debugPrint('Unsupported remote connection for paste: $e');
    }

    if (client == null) {
      _isPasting = false;
      return;
    }

    _activeTransferClient = client;
    // Shared client may have left the last deactivated mark, reset before transmission (synchronous with upload path)
    client.resetCancel();
    progressNotifier.backgroundMode = false;
    _isOperationCancelled = false;
    _isPasting = true;
    activeTab.isLoading = true;
    progressNotifier.value = FileOperationProgress(
      totalFiles: _remoteClipboardItems.length,
      currentFileIndex: 1,
      currentFileName: 'Connecting...',
      percentage: 0.0,
      speedMBs: 0.0,
      eta: Duration.zero,
      totalBytes: 1,
      bytesProcessed: 0,
    );
    notifyListeners();

    try {
      await client.connect();
    } catch (e) {
      debugPrint('Failed to connect to remote server for paste: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).e2(e)),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      activeTab.isLoading = false;
      _isPasting = false;
      notifyListeners();
      return;
    }

    try {
      final totalTopLevel = _remoteClipboardItems.length;

      // Pre-count total files and estimate total bytes for accurate progress
      int totalFileCount = 0;
      int totalBytesAll = 0;
      int topLevelFileBytesSum = 0;
      int topLevelFileCount = 0;
      int directoryFileCount = 0;
      for (final item in _remoteClipboardItems) {
        if (item.isDirectory) {
          final dirCount = await _countRemoteFiles(client, item.path);
          totalFileCount += dirCount;
          directoryFileCount += dirCount;
        } else {
          totalFileCount += 1;
          topLevelFileBytesSum += item.size;
          topLevelFileCount++;
        }
      }
      // Guard against zero
      if (totalFileCount == 0) totalFileCount = totalTopLevel;

      final int averageFileSize = (topLevelFileCount > 0)
          ? (topLevelFileBytesSum / topLevelFileCount).round()
          : 1024 * 1024;
      totalBytesAll = topLevelFileBytesSum + directoryFileCount * averageFileSize;
      if (totalBytesAll <= 0) totalBytesAll = 1;

      progressNotifier.value = FileOperationProgress(
        totalFiles: totalFileCount,
        currentFileIndex: 0,
        currentFileName: 'Starting...',
        percentage: 0.0,
        speedMBs: 0.0,
        eta: Duration.zero,
        totalBytes: totalBytesAll,
        bytesProcessed: 0,
      );

      final targetPath = currentPath;
      int processedFileCount = 0;
      int bytesDone = 0;
      int previousFilesBytes = 0;
      final stopwatch = Stopwatch()..start();
      ConflictResult? cachedResolution;
      // Assue #83: Last file 100% after WebDAV still wants sink.flush()/close()
      // (Big video to 20-30s), close the progress dialogue box and finish at the backstage.
      bool dialogClosedEarly = false;

      for (int i = 0; i < _remoteClipboardItems.length; i++) {
        if (_isOperationCancelled) {
          throw Exception('Cancelled');
        }

        final remoteItem = _remoteClipboardItems[i];

        // Remote - > Local: A "file already exists" window with local copying/ cutting** that is fully consistent.
        // History achieves no renaming of this link, direct downloadFile overlays the same file
        // (User feedback: remote to local without a window) ... Local targets are determined using real file systems.
        // So it's naturally credible, not affected by the page cache.
        final candidateDest = p.join(targetPath, remoteItem.name);
        final decision = await _resolveTransferConflict(
          context: context,
          fileName: remoteItem.name,
          destPath: candidateDest,
          destExists: FileSystemEntity.typeSync(candidateDest) !=
              FileSystemEntityType.notFound,
          destFile: File(candidateDest),
          sourceInfo: _conflictInfoFromRemote(remoteItem),
          cachedResolution: cachedResolution,
          onApplyToAll: (r) => cachedResolution = r,
          uniquePathFor: (desired) =>
              _getUniquePath(p.join(targetPath, desired), remoteItem.isDirectory),
        );
        if (decision == null) throw Exception('Cancelled');
        if (!decision.shouldProcess) continue;
        final destPath = decision.destPath;

        // Embedded limiter: file must not be downloaded when the target position already exists in a folder with the same name
        // (formulates the "X/X" nesting -- remote copying of the occasional creation of a folder with the same name, file)
        // Bug. "Retain both" in the conflict dialogue box already exists
        // Can not delete folder: %s: No such folder
        // Skip the entry and give a clear hint that there will be no static nesting.
        final bool targetTypeConflict = remoteItem.isDirectory
            ? File(destPath).existsSync()
            : Directory(destPath).existsSync();
        if (targetTypeConflict) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                    '${L10n.of(context).msg_transfer_target_conflict}: ${remoteItem.name}'),
                backgroundColor: Colors.orangeAccent,
                behavior: SnackBarBehavior.floating,
              ),
            );
          }
          continue;
        }

        if (remoteItem.isDirectory) {
          // For folders, track progress per-file inside the directory
          final dirStartFileCount = processedFileCount;
          await _downloadRemoteDirectory(
            client,
            remoteItem.path,
            destPath,
            onFileStart: (fileName) {
              processedFileCount++;
              bytesDone = previousFilesBytes + ((processedFileCount - dirStartFileCount) * averageFileSize).round();
              final elapsedSeconds = stopwatch.elapsed.inMilliseconds / 1000.0;
              final speedMBs = elapsedSeconds > 0 && totalBytesAll > 0
                  ? (bytesDone / (1024 * 1024)) / elapsedSeconds
                  : 0.0;
              final remainingBytes = totalBytesAll - bytesDone;
              final etaSeconds = speedMBs > 0 ? (remainingBytes / (1024 * 1024)) / speedMBs : 0.0;

              progressNotifier.value = FileOperationProgress(
                totalFiles: totalFileCount,
                currentFileIndex: processedFileCount,
                currentFileName: fileName,
                percentage: processedFileCount / totalFileCount,
                speedMBs: speedMBs,
                eta: Duration(seconds: etaSeconds.round()),
                totalBytes: totalBytesAll,
                bytesProcessed: bytesDone,
                currentFileBytes: 0,
                currentFileTotal: averageFileSize,
              );
            },
          );
          final dirFileCount = processedFileCount - dirStartFileCount;
          previousFilesBytes += dirFileCount * averageFileSize;
          bytesDone = previousFilesBytes;
        } else {
          // For single files, show byte-level progress within this file
          final fileSize = remoteItem.size > 0 ? remoteItem.size : averageFileSize;

          bytesDone = previousFilesBytes;
          final elapsedSeconds = stopwatch.elapsed.inMilliseconds / 1000.0;
          final speedMBs = elapsedSeconds > 0 && totalBytesAll > 0
              ? (bytesDone / (1024 * 1024)) / elapsedSeconds
              : 0.0;
          progressNotifier.value = FileOperationProgress(
            totalFiles: totalFileCount,
            currentFileIndex: processedFileCount + 1,
            currentFileName: remoteItem.name,
            percentage: processedFileCount / totalFileCount,
            speedMBs: speedMBs,
            eta: Duration.zero,
            totalBytes: totalBytesAll,
            bytesProcessed: bytesDone,
            currentFileBytes: 0,
            currentFileTotal: fileSize,
          );

          await client.downloadFile(remoteItem.path, destPath, (prog) {
            if (dialogClosedEarly) return;
            bytesDone = previousFilesBytes + (fileSize * prog).round();
            final elapsedSeconds = stopwatch.elapsed.inMilliseconds / 1000.0;
            final speedMBs = elapsedSeconds > 0 && totalBytesAll > 0
                ? (bytesDone / (1024 * 1024)) / elapsedSeconds
                : 0.0;
            final remainingBytes = totalBytesAll - bytesDone;
            final etaSeconds = speedMBs > 0 ? (remainingBytes / (1024 * 1024)) / speedMBs : 0.0;

            final currentProcessed = processedFileCount + prog;
            progressNotifier.value = FileOperationProgress(
              totalFiles: totalFileCount,
              currentFileIndex: processedFileCount + 1,
              currentFileName: remoteItem.name,
              percentage: currentProcessed / totalFileCount,
              speedMBs: speedMBs,
              eta: Duration(seconds: etaSeconds.round()),
              totalBytes: totalBytesAll,
              bytesProcessed: bytesDone,
              currentFileBytes: (fileSize * prog).round(),
              currentFileTotal: fileSize,
            );
            // Issue #83: Last package arrives at the closing dialogue box, Flush/disconnect/ directory refresh
            // Continue on the backstage; no 100% progress loop ratio for users 20-30 seconds.
            if (prog >= 1.0 && i == _remoteClipboardItems.length - 1) {
              dialogClosedEarly = true;
              progressNotifier.value = null;
            }
          });
          previousFilesBytes += fileSize;
          bytesDone = previousFilesBytes;
          processedFileCount++;
        }

        if (_isCut) {
          try {
            await client.delete(remoteItem.path, remoteItem.isDirectory);
          } catch (e) {
            debugPrint('Failed to delete remote item after cut: $e');
          }
        }
      }
      stopwatch.stop();
    } catch (e) {
      debugPrint('Error pasting from remote: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e.toString().contains('Cancelled') ? L10n.of(context).msga45bac47 : L10n.of(context).e1(e)),
            backgroundColor: e.toString().contains('Cancelled') ? null : Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      _activeTransferClient = null;
      try {
        await client.disconnect();
      } catch (_) {}
      progressNotifier.value = null;
      if (clearAfterPaste) {
        _clearActiveClipboard();
      }
      activeTab.isLoading = false;
      await loadDirectory(currentPath, showLoading: false, clearCache: true);
      // Cutting operation: refreshing remote source directory._clearActiveClipboard() _isCut/_remoteClipboardItes,
      // remoteWasCut/remoteSourceConn/remoteSourceDir.
      if (remoteWasCut && remoteSourceConn != null) {
        for (int i = 0; i < _tabs.length; i++) {
          if (_tabs[i].isRemote && _tabs[i].currentPath == remoteSourceDir) {
            try {
              final tabClient = createRemoteClient(_tabs[i].remoteConnection!);
              await tabClient.connect();
              _tabs[i].remoteClient = tabClient;
              await loadDirectoryForTab(i, remoteSourceDir, showLoading: false, clearCache: true);
            } catch (e) {
              debugPrint('Failed to refresh remote source tab: $e');
            }
            break;
          }
        }
        // Broadcasting to full screen RemoteExplorerScreen (non-tab) to update the current directory,
        // Avoid "Remaining from original file / Loss of page after return".
        _remoteSourceChangedController.add(RemoteSourceChanged(remoteSourceConn, remoteSourceDir));
      }
      notifyListeners();
    }
  }

  Future<void> _pasteLocalToRemote(BuildContext context, bool clearAfterPaste) async {
    final client = activeTab.remoteClient;
    if (client == null) {
      progressNotifier.value = null;
      return;
    }
    // Record upload target tab index: Uploading target is currently active remote tab, but the user may be in transit
    // Switch to another panel, so first capture it and then refine the target tab (to avoid contamination of active panels).
    final int targetTabIndex = activeTabIndex;

    // _clearActiveClipboard() will empty _isCut/_clipboardPaths in final
    // Cut source information for updating local source directory after completion.
    final bool localWasCut = _isCut;
    final List<String> localSourcePaths = List<String>.from(_clipboardPaths);

    _activeTransferClient = client;
    // Share client (activeTab.remoteClient) with possible remnants of last cancelled markings, reset before transmission
    client.resetCancel();
    progressNotifier.backgroundMode = false;
    _isOperationCancelled = false;
    _isPasting = true;
    activeTab.isLoading = true;
    notifyListeners();

    // Record information on last upload file for active finalisation by scheduleRemoteRefreshAfterUpload
    String? lastUploadedName;
    int lastUploadedSize = 0;

    try {
      final totalTopLevel = _clipboardPaths.length;

      // Accurate counting of total files and total bytes (recursively past directories) to replace the original "file in directory"
      // "Averaging size estimates" is used to make progress bar denominators accurate.
      // Use compute() to move synchronization back to a separate isolate to avoid the main thread, jank.
      final stats = await compute(_countLocalFilesAndBytesIsolate, List<String>.from(_clipboardPaths));
      int totalFileCount = stats[0];
      int totalBytesAll = stats[1];
      // The restricted source (other applications of Android/data - obb files) is not visible at PLH1PH IO.
      // isolate 0; supplemented with shell real count and parsing available bypass mode for uploading
      bool? bypassUseRoot;
      if (_clipboardPaths.any(_needsBypass)) {
        bypassUseRoot = await _resolveBypassMode();
        if (bypassUseRoot == null) {
          throw Exception('Restricted source requires ROOT or Shizuku');
        }
        for (final path in _clipboardPaths.where(_needsBypass)) {
          final st = await RootShizukuService.statItem(path, useRoot: bypassUseRoot);
          if (st == null) continue;
          if (st.isDirectory) {
            final r = await _countRestrictedFilesAndBytes(path, bypassUseRoot);
            totalFileCount += r[0];
            totalBytesAll += r[1];
          } else {
            totalFileCount += 1;
            totalBytesAll += st.size;
          }
        }
      }
      if (totalFileCount == 0) totalFileCount = totalTopLevel;
      if (totalBytesAll <= 0) totalBytesAll = 1;

      int processedFileCount = 0;
      int bytesDone = 0;
      // & upload progress synthesizing: Each file has been independently recorded by bytes and no longer relies on "one at a time."
      // previousFilesBytes hypothesis for "file" (for details _UploadProgressTracker).
      late final _UploadProgressTracker _tracker =
          _UploadProgressTracker(totalBytesAll, totalFileCount);
      int _lastTrackerBytes = 0;
      // Slide window real-time rate: avoid a continuous decline in the cumulative average speed when the file stops.
      final speedTracker = _TransferSpeedTracker(window: const Duration(seconds: 2));
      // Surgery: onProgress per 64KB call once (about 16,000 times per second in gigabytes) for WebDAV/FTP
      // If every time speedTracker.add triggers O(n) _evict, 2 s window accumulates tens of thousands of samples
      // As a result, O (n2) decreased performance, slowed the event cycle, speed and speed of Caden.
      // bytesDone/ percententage (O(1) update, speedTracker.add limit to one per 50ms.
      int pendingSpeedDelta = 0;
      DateTime? lastSpeedUpdate;

      // Harmonize tectonic progress notifications to ensure consistency / bytesProcessed / spoke / eta.
      // [key] uniquely identifying a file (joint distribution of job by remotePath); with filename when omitted.
      void emitProgress(String fileName, int currentFileSize, double currentFileProg,
          {String? key}) {
        // Secured: Each file is accumulated independently by _tracker. tracker.touch internal
        // Clamp to [0,1] and in line with file (repeated / disorderly reset does not reverse reported progress).
        _tracker.touch(key ?? fileName, fileName, currentFileSize, currentFileProg);
        final newBytes = _tracker.bytesDone;
        if (newBytes > _lastTrackerBytes) {
          pendingSpeedDelta += newBytes - _lastTrackerBytes;
          _lastTrackerBytes = newBytes;
          final now = DateTime.now();
          if (lastSpeedUpdate == null ||
              now.difference(lastSpeedUpdate!) >= const Duration(milliseconds: 50)) {
            speedTracker.add(pendingSpeedDelta);
            pendingSpeedDelta = 0;
            lastSpeedUpdate = now;
          }
        }
        bytesDone = newBytes;
        processedFileCount = _tracker.filesDone;
        final pct = (bytesDone / totalBytesAll).clamp(0.0, 1.0);
        final speedMBs = speedTracker.currentMBs();
        final remainingBytes = totalBytesAll - bytesDone;
        final etaSeconds = speedMBs > 0
            ? (remainingBytes / (1024 * 1024)) / speedMBs
            : 0.0;
        // Inner progress bar fixed tracking of "Focus file" (first inbound and incomplete): single push, complete one talent
        // Cut the next one and do not jump back to any file; name and progress are taken from the same file.
        progressNotifier.value = FileOperationProgress(
          totalFiles: totalFileCount,
          currentFileIndex: processedFileCount + (_tracker.inFlight > 0 ? 1 : 0),
          currentFileName:
              _tracker.focusName.isEmpty ? fileName : _tracker.focusName,
          percentage: pct,
          speedMBs: speedMBs,
          eta: Duration(seconds: etaSeconds.round()),
          totalBytes: totalBytesAll,
          bytesProcessed: bytesDone,
          currentFileBytes: _tracker.focusBytes,
          currentFileTotal: _tracker.focusSize,
        );
      }

      ConflictResult? cachedResolution;
      // The target remote directory 'existing entries' cache (by directory) for renaming and window information.
      final Map<String, Map<String, ConflictFileInfo>> remoteEntriesCache = {};

      // Top files are collected first, harmonized and uploaded after circulation (WebDAV / OpenList et al. only)
      // Supported simultaneous client to cross-routine, so "record multiple files to remote"
      // Local->server-> web drive waits to overlap and doesn't have to wait for the last one to pass the next.
      final List<_UploadJob> _pendingFileJobs = [];
      final List<_CutItem> _pendingCutItems = [];

      for (int i = 0; i < _clipboardPaths.length; i++) {
        if (_isOperationCancelled) throw Exception('Cancelled');

        final srcPath = _clipboardPaths[i];
        final name = p.basename(srcPath);
        String destPath = _buildRemotePath(currentPath, name);
        var isDir = FileSystemEntity.typeSync(srcPath) == FileSystemEntityType.directory;

        // Restricted source: typeSync not visible, determined by shell stat (non-existent or skipping)
        if (bypassUseRoot != null && _needsBypass(srcPath)) {
          final st = await RootShizukuService.statItem(srcPath, useRoot: bypassUseRoot);
          if (st == null) continue;
          isDir = st.isDirectory;
        }

        // In situ encryption source: ** Virtually specified path in clipboard and cryptographic entity on disk (clear application)
        // Data / Unregistered Directory in particular) ... and local defined semantic "ciphertext-> target"
        // Unanimous (see [_cryptAwareTransferFile]): **System uploads** (disk password +)
        // ciphertext section), do not automatically decrypt -- remote without key, "specify name + ciphertext content"
        // If you can't open a fake file, it's legal to be recognizable by the application/ Crypt tool.
        // Delete the physical source on disk after cutting successfully (virtual path typeSync is notFound,
        // You can't delete a branch. It was reported directly before.
        // 「Local file not found」。
        final cryptSrc = await _analyzeCryptSource(srcPath);
        if (cryptSrc.mount != null && cryptSrc.isEncrypted) {
          final diskName = p.basename(cryptSrc.physical);
          destPath = _buildRemotePath(currentPath, diskName);
          final destEntriesCrypt = await _remoteEntriesForConflict(
            client,
            currentPath,
            remoteEntriesCache,
          );
          final decisionCrypt = await _resolveTransferConflict(
            context: context,
            fileName: diskName,
            destPath: destPath,
            destExists: destEntriesCrypt.containsKey(diskName),
            sourceFile: File(cryptSrc.physical),
            destInfo: destEntriesCrypt[diskName],
            cachedResolution: cachedResolution,
            onApplyToAll: (r) => cachedResolution = r,
            uniquePathFor: (desired) {
              final unique = uniqueNameAgainst(
                destEntriesCrypt.keys.toSet(),
                desired,
              );
              destEntriesCrypt[unique] =
                  destEntriesCrypt[diskName] ?? const ConflictFileInfo();
              return _buildRemotePath(currentPath, unique);
            },
          );
          if (decisionCrypt == null) throw Exception('Cancelled');
          if (decisionCrypt.shouldProcess) {
            destPath = decisionCrypt.destPath;
            if (cryptSrc.isDirectory) {
              // Confidential directory: upload directly through **Physics** directory -- the password is real on disk
              // Exists, uploading as it is at the same price (synonym with local branch).
              await _uploadLocalDirectory(
                client,
                cryptSrc.physical,
                destPath,
              onFileProgress: (fileName, fileSize, prog, key) {
                emitProgress(fileName, fileSize, prog, key: key);
              },
              onJobDone: (n, s) {
                lastUploadedName = n;
                lastUploadedSize = s;
              },
              );
            } else {
              int fileSize = 0;
              try {
                fileSize = File(cryptSrc.physical).lengthSync();
              } catch (_) {}
              emitProgress(diskName, fileSize, 0.0);
              try {
                await client.uploadFile(cryptSrc.physical, destPath, (prog) {
                  emitProgress(diskName, fileSize, prog);
                });
              } catch (e) {
                if (client.isCancelled) throw Exception('Cancelled');
                rethrow;
              }
              // Could not close temporary folder: %s
              emitProgress(diskName, fileSize, 1.0);
              lastUploadedName = p.basename(destPath);
              lastUploadedSize = fileSize;
            }
            destEntriesCrypt[p.basename(destPath)] = ConflictFileInfo(
              modified: DateTime.now(),
            );
            if (_isCut) {
              try {
                await _deletePhysical(
                  cryptSrc.physical,
                  isDir: cryptSrc.isDirectory,
                );
              } catch (e) {
                debugPrint('Failed to delete crypt source after cut: $e');
              }
            }
          }
          continue;
        }

        // Rename: Make a real LIST (by directory cache) for the target remote directory and no longer just look at the page
        // Cache activeTab.currentFiles - Old writings do not rename when the directory is not loaded/ list expires.
        // It will either overwrite or write one more (user feedback: remote from local to no window).
        final destEntries =
            await _remoteEntriesForConflict(client, currentPath, remoteEntriesCache);
        final decision = await _resolveTransferConflict(
          context: context,
          fileName: name,
          destPath: destPath,
          destExists: destEntries.containsKey(name),
          sourceFile: File(srcPath),
          destInfo: destEntries[name],
          cachedResolution: cachedResolution,
          onApplyToAll: (r) => cachedResolution = r,
          uniquePathFor: (desired) {
            final unique = uniqueNameAgainst(destEntries.keys.toSet(), desired);
            destEntries[unique] = destEntries[name] ?? const ConflictFileInfo();
            return _buildRemotePath(currentPath, unique);
          },
        );
        if (decision == null) throw Exception('Cancelled');
        if (!decision.shouldProcess) continue;
        destPath = decision.destPath;

        if (isDir) {
          await _uploadLocalDirectory(
            client,
            srcPath,
            destPath,
            bypassUseRoot: bypassUseRoot,
            // Recount to "file complete" (formerly onFileStart): emitProgress
            // Show current file serial numbers with `processedFileCount + 1`, if self-incremented in advance, in directory
            // The first file will be shown as 2/N. Single file branches are self-incremented after completion, and the two must be identical.
              onFileProgress: (fileName, fileSize, prog, key) {
                emitProgress(fileName, fileSize, prog, key: key);
              },
            onJobDone: (n, s) {
              lastUploadedName = n;
              lastUploadedSize = s;
            },
          );
          if (_isCut) {
            _pendingCutItems.add(_CutItem(
              srcPath: srcPath,
              isDir: true,
              bypassUseRoot: bypassUseRoot,
            ));
          }
        } else {
          // Restricted source: shell cp saved to app external cache (app readable),
          // Upload suspense file, clean up after completion; size shell stat result
          String? stagedPath;
          String uploadSrc = srcPath;
          int fileSize;
          if (bypassUseRoot != null && _needsBypass(srcPath)) {
            final st = await RootShizukuService.statItem(srcPath, useRoot: bypassUseRoot);
            if (st == null) continue;
            fileSize = st.size;
            stagedPath = await _stageRestrictedFile(srcPath, bypassUseRoot);
            uploadSrc = stagedPath;
          } else {
            try {
              fileSize = File(srcPath).lengthSync();
            } catch (_) {
              fileSize = 0;
            }
          }

          // Preheat frames must be combined with key=destPath:_runUplouadJobs/completed
          // j.remotePath When key. If there's a default here (with file name as key), tracker will be for each
          // A top file makes a ghost entry "never updated nor settled" and it's in the front line.
          // - The inner progress bar (focus = first inserted entry in transit) will always point to the ghost at 0%.
          // OpenList The proxy mode uploads long before the inner progress bar card 0 is noticed.
          emitProgress(name, fileSize, 0.0, key: destPath);
          // Do not upload here: collect as an operation, harmonize and upload after the cycle is completed
          // (see "Batch and upload top file" below). Cut source delete and delay processing.
          _pendingFileJobs.add(_UploadJob(
            name: name,
            localPath: uploadSrc,
            remotePath: destPath,
            size: fileSize,
            stagedPath: stagedPath,
            srcPath: srcPath,
            isCut: _isCut,
            bypassUseRoot: bypassUseRoot,
          ));
        }

        // Enter the target directory cache: if there is a follow-up entry with the same name (from a different source directory) in the same paste,
        // It's a conflict, not the previous one that just uploaded it.
        destEntries[p.basename(destPath)] =
            ConflictFileInfo(modified: DateTime.now());
      }

      // - batch and upload top file -
      // Collect only _pendingFileJobs, not one by one; here is a one-time and upload
      // (WebDAV / OpenList Walking in and out, waiting for "local->server-> webpad" between files,
      // No more waiting for the last web drive to pass the next one, saving a lot of local-- server free bandwidth.
      if (_pendingFileJobs.isNotEmpty) {
        await _runUploadJobs(
          client,
          _pendingFileJobs,
          onFileProgress: (name, size, prog, key) =>
              emitProgress(name, size, prog, key: key),
          onJobDone: (n, s) {
            lastUploadedName = n;
            lastUploadedSize = s;
          },
        );
      }

      // - cut mode: Delay to remove local source -
      // The source must be deleted after all simultaneous uploads have been successfully completed, otherwise the cancellation failed/ will throw away the source file.
      if (_isCut) {
        // 1) Top Directory Source (with Restricted Directory, Walking shell Delete)
        for (final cut in _pendingCutItems) {
          if (_isOperationCancelled) break;
          try {
            if (cut.bypassUseRoot != null && _needsBypass(cut.srcPath)) {
              await RootShizukuService.deleteItem(
                  cut.srcPath, useRoot: cut.bypassUseRoot!);
            } else {
              await _deletePhysical(cut.srcPath, isDir: cut.isDir);
            }
          } catch (e) {
            debugPrint('Failed to delete local source dir after cut: $e');
          }
        }
        // 2) Top file source (advertised only with successful upload)
        for (final job in _pendingFileJobs) {
          if (!job.isCut || job.srcPath == null) continue;
          if (_isOperationCancelled) break;
          try {
            if (job.bypassUseRoot != null && _needsBypass(job.srcPath!)) {
              await RootShizukuService.deleteItem(
                  job.srcPath!, useRoot: job.bypassUseRoot!);
            } else {
              await _deletePhysical(job.srcPath!, isDir: false);
            }
          } catch (e) {
            debugPrint('Failed to delete local source file after cut: $e');
          }
        }
      }

      // At the end of the upload loop, the server may still be aiming at finalising temporary files.
      // Finalization testing and directory refreshing is done by scheduleRemoteRefreshAfterUpload backstage interrogation
      // (Ratting paths no longer wait for finalisation, avoid running FTP connections at the same time as queries leading to competition and retreat)
    } catch (e) {
      debugPrint('Error pasting local to remote: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e.toString().contains('Cancelled') ? L10n.of(context).msga45bac47 : L10n.of(context).e1(e)),
            backgroundColor: e.toString().contains('Cancelled') ? null : Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      _activeTransferClient = null;
      progressNotifier.value = null;
      if (clearAfterPaste) _clearActiveClipboard();
      // Note: **No longer** refresh target remote tab immediately after uploading (old logic immediately LIST visible)
      // Directory, staging medium to store the openlist server -- temporary file + target file 0KB growth --
      // Exposure to Users, see Question 2/Question 3.
      // [scheduleRemoteRefreshAfterUpload] (rounding of finalizeUpload, only after finalisation)
      // A one-time refreshing of the Visible Directory) to avoid users seeing an intermediate state and also eliminate FTP single-link HF LIST competition.
      // Cut operation: Refresh local source directory. _clearActiveClipboard() _isCut/_clipboardPaths,
      // localWasCut/localSourcePaths.
      if (localWasCut && localSourcePaths.isNotEmpty) {
        await refreshLocalSourceAfterCut(localSourcePaths);
      }
      activeTab.isLoading = false;
      _isPasting = false;
      // Reset delabelling: scheduleRemoteRefreshAfterUpload is required even if transmission is cancelled
      // Implement at least one update to clean up the remaining temporary file displays in the directory.
      _isOperationCancelled = false;
      notifyListeners();
      // Uploading back-up server may delay clearing temporary files and repaint again to ensure UI is clean.
      // Note: This must be started after _isPasting=false, otherwise the backstage rounder will be triggered by _IsPastining
      // Still true and exited immediately, causing UI to not automatically refresh.
      scheduleRemoteRefreshAfterUpload(
        currentPath,
        targetTabIndex,
        targetName: lastUploadedName ?? '',
        expectedSize: lastUploadedSize,
      );
    }
  }

  /// Local Clipboard - > Remote Encryption Directory (cryptremote://) paste.
  ///
  /// Share [_encryptUploadEntry] (`encryptPlain: false`) with the "encrypted upload" menu, so:
  /// - Express entry - > **System upload, not automatically encrypted** (2026-10-24 user request: in encryption directory)
  /// ciphertext can coexist with ordinary files, which should be reproduced in a normal file;
  ///- **encrypted entry** (copyed from local encrypt directory, or previously downloaded ciphertext)
  ///- > Text by integer, ** No secondary encryption**.
  ///
  /// [_pasteLocalToRemote]: The link does not support the transmission of encrypted messages, and conflict determination
  /// takes place in a cryptographic space that does not match the real name space of decrypted view.
  ///
  /// Rename to [_resolveTransferConflict]
  /// target directory** real LIST**, not page cache). Only upload successful when clipboard is "cut"
  /// entry to delete local source.
  Future<void> _pasteLocalToRemoteCrypt(
    BuildContext context,
    bool clearAfterPaste,
  ) async {
    final client = activeTab.remoteClient;
    if (client == null) {
      progressNotifier.value = null;
      return;
    }
    final mount = await _activeCryptRemoteMount();
    if (mount == null) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).vault_remote_crypt_open_failed),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    if (!context.mounted) return;

    final int targetTabIndex = activeTabIndex;
    final virtualDir = activeTab.currentPath;
    final serverParent = mount.virtualToRemoteServerPath(virtualDir);
    final bool localWasCut = _isCut;
    final List<String> sourcePaths = List<String>.from(_clipboardPaths);
    if (sourcePaths.isEmpty) return;

    _activeTransferClient = client;
    client.resetCancel();
    progressNotifier.backgroundMode = false;
    _isOperationCancelled = false;
    _isPasting = true;
    activeTab.isLoading = true;
    _showTransferProgressDialog(context);
    notifyListeners();

    try {
      // The real entry in the target directory (name ** after decrypting) - renamed only for this LIST.
      final destEntries = <String, ConflictFileInfo>{};
      try {
        final listed =
            await RemoteCryptDirectoryLister(mount, client).listDirectory(
          virtualDir,
          showHidden: true,
          onlyEncrypted: false,
        );
        for (final e in listed) {
          destEntries[e.name] =
              ConflictFileInfo(size: e.size, modified: e.modified);
        }
      } catch (e) {
        debugPrint('[Z3nF113] Encrypted upload: failed to list target ciphertext directory $serverParent: $e');
      }

      // Parse local sources into "real disk path": entry in local encrypted directory is ** virtual path**
      // File(src) can't read.
      // isEncrypted decides on service end-of-name space: ciphertext entries (consistent with the semantics of direct transmission)
      // Explicit entry with an explicit name (as uploaded, see encryptPlain for [_encryptUploadEntry]).
      final resolved =
          <({String src, String physical, bool isDir, bool isEncrypted})>[];
      for (final src in sourcePaths) {
        if (src.startsWith('cryptremote://') || src.startsWith('remote://')) {
          // : Remote entries should not come here ( copying remote entries will leave a remote clipboard, go
          // cryptRemoteCopyOrMove. Skip when you show up. Don't use virtual paths as local files.
          debugPrint('[Z3nF113] Encrypted upload: skipping non-local entry $src');
          continue;
        }
        final a = await _analyzeCryptSource(src);
        resolved.add((
          src: src,
          physical: a.physical,
          isDir: a.isDirectory,
          isEncrypted: a.isEncrypted,
        ));
      }
      if (resolved.isEmpty) return;

      // The progress denominator uses ** disk real path** statistics: Virtual path disks of encrypted directory entries do not exist.
      // It counts the bytes as zero.
      final stats = await compute(
        _countLocalFilesAndBytesIsolate,
        resolved.map((r) => r.physical).toList(),
      );
      final int totalFiles = stats[0] > 0 ? stats[0] : resolved.length;
      int totalBytes = stats[1];
      if (totalBytes <= 0) totalBytes = 1;

      int previousFilesBytes = 0;
      int processedFiles = 0;
      ConflictResult? cachedResolution;
      final tmpDir = await _cryptTmpDir();
      try {
        for (var i = 0; i < resolved.length; i++) {
          if (_isOperationCancelled) throw Exception('Cancelled');
          final src = resolved[i].src;
          final localPhysical = resolved[i].physical;
          final isDir = resolved[i].isDir;
          final entryIsCipher = resolved[i].isEncrypted;
          final base = p.basename(src);
          // The number of single bytes is also measured by the real path on disk, otherwise the current file of the directory entry is encrypted
          // The size is constant.
          final itemBytes = (await compute(
            _countLocalFilesAndBytesIsolate,
            <String>[localPhysical],
          ))[1];

          // (a) The service name of the authentic name space, which was re-encrypted by the real name;
          // The specified entry is uploaded as it is, and the service name itself (non-encrypted).
          final desiredPlain =
              _plainNameForCryptUpload(base, mount, isDirectory: isDir);
          var finalPlain = desiredPlain;
          String serverPathFor(String plain) => _joinRemotePath(
                serverParent,
                entryIsCipher
                    ? (isDir
                        ? mount.crypt.encryptDirName(plain)
                        : mount.crypt.encryptFileName(plain))
                    : plain,
              );

          // The window needs BuildContext: this paste has been destroyed and will be removed.
          // (or you'll play a dialogue box on an unmounted tree)
          if (!context.mounted) throw Exception('Cancelled');
          final decision = await _resolveTransferConflict(
            context: context,
            fileName: desiredPlain,
            destPath: serverPathFor(desiredPlain),
            destExists: destEntries.containsKey(desiredPlain),
            sourceFile: isDir ? null : File(localPhysical),
            destInfo: destEntries[desiredPlain],
            cachedResolution: cachedResolution,
            onApplyToAll: (r) => cachedResolution = r,
            uniquePathFor: (name) {
              final unique = uniqueNameAgainst(destEntries.keys.toSet(), name);
              finalPlain = unique;
              return serverPathFor(unique);
            },
          );
          if (decision == null) throw Exception('Cancelled');
          if (!decision.shouldProcess) continue;

          final int baseBytes = previousFilesBytes;
          await _encryptUploadEntry(
            localPhysical,
            client,
            mount,
            serverParent,
            tmpDir.path,
            (name, prog) {
              final done = baseBytes + (itemBytes * prog).round();
              progressNotifier.value = FileOperationProgress(
                totalFiles: totalFiles,
                currentFileIndex: processedFiles + 1,
                currentFileName: name,
                percentage: (done / totalBytes).clamp(0.0, 1.0),
                speedMBs: 0.0,
                eta: Duration.zero,
                totalBytes: totalBytes,
                bytesProcessed: done,
                currentFileBytes: (itemBytes * prog).round(),
                currentFileTotal: itemBytes,
              );
            },
            plainNameOverride: finalPlain,
            // Paste synonyms: The specified entry is uploaded as it is (not automatically encrypted) and the ciphertext entry remains straight.
            encryptPlain: false,
          );
          previousFilesBytes += itemBytes;
          processedFiles++;

          // Login to target directory cache: Follow-up entries with same name (from different source directories) on the same paste should also
          // It's called conflict, not covering the previous upload.
          destEntries[finalPlain] = ConflictFileInfo(modified: DateTime.now());

          if (localWasCut) {
            try {
              final type = FileSystemEntity.typeSync(localPhysical);
              if (type == FileSystemEntityType.directory) {
                await Directory(localPhysical).delete(recursive: true);
              } else {
                await File(localPhysical).delete();
              }
            } catch (e) {
              debugPrint('[Z3nF113] Failed to delete local source after encrypted upload: $e');
            }
          }
        }
      } finally {
        try {
          tmpDir.deleteSync(recursive: true);
        } catch (_) {}
      }

      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).quick_transfer_complete),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      debugPrint('[Z3nF113] Local → remote encryption directory paste failed: $e');
      if (context.mounted) {
        final cancelled = e.toString().contains('Cancelled');
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              cancelled
                  ? L10n.of(context).msga45bac47
                  : '${L10n.of(context).vault_encrypt_upload_failed}: $e',
            ),
            backgroundColor: cancelled ? null : Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      _activeTransferClient = null;
      progressNotifier.value = null;
      _isPasting = false;
      _isOperationCancelled = false;
      if (clearAfterPaste) _clearActiveClipboard();
      if (localWasCut && sourcePaths.isNotEmpty) {
        await refreshLocalSourceAfterCut(sourcePaths);
      }
      try {
        await loadDirectoryForTab(
          targetTabIndex,
          virtualDir,
          showLoading: false,
          clearCache: true,
        );
      } catch (_) {}
      activeTab.isLoading = false;
      notifyListeners();
    }
  }

  Future<void> _pasteRemoteToRemote(BuildContext context, bool clearAfterPaste) async {
    final sourceClient = await _createRemoteClient(_remoteClipboardConnection!);
    final targetClient = activeTab.remoteClient;
    if (sourceClient == null || targetClient == null) {
      progressNotifier.value = null;
      return;
    }
    // Record uploads the target tab index (the uploading target is currently active remote tab) for accurate updating after completion.
    final int targetTabIndex = activeTabIndex;

    // _clearActiveClipboard() will empty _isCut/_remoteClipboardItes in final
    // Cut source information for refreshing the source directory after completion.
    final bool r2rWasCut = _isCut;
    final NetworkConnectionModel? r2rConn = _remoteClipboardConnection;
    final String r2rSourceDir = _remoteClipboardItems.isNotEmpty
        ? p.dirname(_remoteClipboardItems.first.path)
        : '/';

    // Cut under the same remote server: move directly rename to avoid downloading locally before uploading it.
    // Copying (non-cut) still goes download+upload; cutting across servers also has to be physically transmitted.
    final bool sameServerCut = _isCut &&
        _remoteClipboardConnection != null &&
        activeTab.remoteConnection != null &&
        _isSameRemoteConnection(_remoteClipboardConnection!, activeTab.remoteConnection!);

    progressNotifier.backgroundMode = false;
    _isOperationCancelled = false;
    _isPasting = true;
    activeTab.isLoading = true;
    notifyListeners();

    final tempDir = Directory('/storage/emulated/0/Z3nF113/.temp_${DateTime.now().millisecondsSinceEpoch}');
    if (!tempDir.existsSync()) tempDir.createSync(recursive: true);

    // Record information on last upload file for active finalisation by scheduleRemoteRefreshAfterUpload
    String? lastUploadedName;
    int lastUploadedSize = 0;

    try {
      await sourceClient.connect();
      final totalTopLevel = _remoteClipboardItems.length;

      // Accurate counting of total files and total bytes (recursively through remote directories) instead of "files in the directory"
      // Estimation with average size. Remote-> remote download + upload, total bytes x2.
      int totalFileCount = 0;
      int totalBytesAll = 0;
      if (sameServerCut) {
        // Moving with the server is a service-end metadata operation that does not actually transmit bytes, and progress is done by file number.
        totalFileCount = totalTopLevel;
        totalBytesAll = 1;
      } else {
        for (final item in _remoteClipboardItems) {
          if (item.isDirectory) {
            final r = await _countRemoteFilesAndBytes(sourceClient, item.path);
            totalFileCount += r.fileCount;
            totalBytesAll += r.totalBytes;
          } else {
            totalFileCount += 1;
            totalBytesAll += item.size;
          }
        }
        if (totalFileCount == 0) totalFileCount = totalTopLevel;
        totalBytesAll *= 2; // Download + Upload
        if (totalBytesAll <= 0) totalBytesAll = 1;
      }

      int processedFileCount = 0;
      int bytesDone = 0;
      int previousFilesBytes = 0;
      ConflictResult? cachedResolution;
      // The target remote directory 'existing entries' cache (by directory) for renaming and window information.
      final Map<String, Map<String, ConflictFileInfo>> remoteEntriesCache = {};
      // Slide window real-time rate: avoid a continuous decline in the cumulative average speed when the file stops.
      final speedTracker = _TransferSpeedTracker(window: const Duration(seconds: 2));
      // Stream: same as _pastocalToRemote, avoid high frequency onProgress causing O(n2) performance problems.
      int pendingSpeedDelta = 0;
      DateTime? lastSpeedUpdate;

      // Harmonize tectonic progress notifications to ensure consistency / bytesProcessed / spoke / eta.
      // Remote-> total bytes = real bytes x2 (download + upload), previousFilesBytes
      // Add fileSize to download completion and upload completion respectively, increasing bytesDone continuously.
      void emitProgress(String fileName, int currentFileSize, double currentFileProg) {
        final newBytesDone = previousFilesBytes + (currentFileSize * currentFileProg).round();
        if (newBytesDone > bytesDone) {
          pendingSpeedDelta += newBytesDone - bytesDone;
          bytesDone = newBytesDone;
          final now = DateTime.now();
          if (lastSpeedUpdate == null ||
              now.difference(lastSpeedUpdate!) >= const Duration(milliseconds: 50)) {
            speedTracker.add(pendingSpeedDelta);
            pendingSpeedDelta = 0;
            lastSpeedUpdate = now;
          }
        }
        final pct = (bytesDone / totalBytesAll).clamp(0.0, 1.0);
        final speedMBs = speedTracker.currentMBs();
        final remainingBytes = totalBytesAll - bytesDone;
        final etaSeconds = speedMBs > 0 ? (remainingBytes / (1024 * 1024)) / speedMBs : 0.0;
        progressNotifier.value = FileOperationProgress(
          totalFiles: totalFileCount,
          currentFileIndex: processedFileCount + 1,
          currentFileName: fileName,
          percentage: pct,
          speedMBs: speedMBs,
          eta: Duration(seconds: etaSeconds.round()),
          totalBytes: totalBytesAll,
          bytesProcessed: bytesDone,
          currentFileBytes: (currentFileSize * currentFileProg).round(),
          currentFileTotal: currentFileSize,
        );
      }

      // Progress in the number of files moved with the server (metadata operations do not actually byte transmit, no speed rate).
      void emitMoveProgress(String name, int index, int total) {
        final pct = total > 0 ? (index / total).clamp(0.0, 1.0) : 1.0;
        progressNotifier.value = FileOperationProgress(
          totalFiles: total,
          currentFileIndex: index,
          currentFileName: name,
          percentage: pct,
          speedMBs: 0.0,
          eta: Duration.zero,
          totalBytes: total,
          bytesProcessed: index,
        );
      }

      for (int i = 0; i < _remoteClipboardItems.length; i++) {
        if (_isOperationCancelled) throw Exception('Cancelled');

        final remoteItem = _remoteClipboardItems[i];
        final tempPath = p.join(tempDir.path, remoteItem.name);
        String destPath = _buildRemotePath(currentPath, remoteItem.name);

        // Rename detection: A window consistent with local replication (real LIST for target remote directory, see
        // _remoteEntriesForConflict). old implementation only looks at page caches and passes windows on both sides
        // File(') - > Size `0 B`, Time Display `1970-01-01`, equals no information available.
        final destEntries =
            await _remoteEntriesForConflict(targetClient, currentPath, remoteEntriesCache);
        final destExists = destEntries.containsKey(remoteItem.name);
        final decision = await _resolveTransferConflict(
          context: context,
          fileName: remoteItem.name,
          destPath: destPath,
          destExists: destExists,
          sourceInfo: _conflictInfoFromRemote(remoteItem),
          destInfo: destEntries[remoteItem.name],
          cachedResolution: cachedResolution,
          onApplyToAll: (r) => cachedResolution = r,
          uniquePathFor: (desired) {
            final unique = uniqueNameAgainst(destEntries.keys.toSet(), desired);
            destEntries[unique] =
                destEntries[remoteItem.name] ?? const ConflictFileInfo();
            return _buildRemotePath(currentPath, unique);
          },
        );
        if (decision == null) throw Exception('Cancelled');
        if (!decision.shouldProcess) continue;
        destPath = decision.destPath;
        final bool overwriteExisting =
            destExists && decision.resolution == ConflictResult.overwrite;

        // Cut with server: Priority server rename moves directly, avoids downloading to local and uploading.
        // Fall back to the download+upload general process when rename fails (individual agreement/ directory is not supported).
        bool movedInPlace = false;
        if (sameServerCut) {
          try {
            // Overwrite existing target: MOVE default is not overwritten and the target needs to be deleted first;
            // Most of the other agreements automatically overwrite and delete targets without side effects.
            if (overwriteExisting) {
              try {
                await targetClient.delete(destPath, remoteItem.isDirectory);
              } catch (_) {}
            }
            await targetClient.rename(remoteItem.path, destPath);
            processedFileCount++;
            emitMoveProgress(remoteItem.name, processedFileCount, totalTopLevel);
            movedInPlace = true;
          } catch (e) {
            debugPrint('Remote in-place move failed, fallback to download+upload: $e');
          }
        }

        if (!movedInPlace) {
          // Step 1: Download from source remote to local temp
          if (remoteItem.isDirectory) {
            await _downloadRemoteDirectory(
              sourceClient,
              remoteItem.path,
              tempPath,
              onFileStart: (fileName) {
                processedFileCount++;
              },
              onFileProgress: (fileName, fileSize, prog) {
                emitProgress(fileName, fileSize, prog);
                if (prog >= 1.0) {
                  previousFilesBytes += fileSize;
                }
              },
            );
            // Step 2: Upload from local temp to target remote
            await _uploadLocalDirectory(
              targetClient,
              tempPath,
              destPath,
              onFileStart: (fileName) {
                processedFileCount++;
              },
              onFileProgress: (fileName, fileSize, prog, key) {
                emitProgress(fileName, fileSize, prog);
                if (prog >= 1.0) {
                  previousFilesBytes += fileSize;
                }
              },
            );
          } else {
            final fileSize = remoteItem.size > 0 ? remoteItem.size : 0;
            // Download phase
            await sourceClient.downloadFile(remoteItem.path, tempPath, (prog) {
              emitProgress(remoteItem.name, fileSize, prog);
            });
            previousFilesBytes += fileSize;
            // Uploading stage
            await targetClient.uploadFile(tempPath, destPath, (prog) {
              emitProgress(remoteItem.name, fileSize, prog);
            });
            previousFilesBytes += fileSize;
            processedFileCount++;
            lastUploadedName = p.basename(destPath);
            lastUploadedSize = fileSize;
          }
        }

        // Enter the target directory cache: if there is an entry with the same name (from a different source directory) in the same paste,
        // And it's a conflict, not the one that just passed.
        destEntries[p.basename(destPath)] = ConflictFileInfo(modified: DateTime.now());

        // Step 3: Delete source if cut (rename path moved source file without deletion)
        if (_isCut && !movedInPlace) {
          try {
            await sourceClient.delete(remoteItem.path, remoteItem.isDirectory);
          } catch (e) {
            debugPrint('Failed to delete remote source item after cut: $e');
          }
        }
      }

      // Service-end final testing and directory refreshing is done by the scheduleRemoteRefreshAfterUpload roundup
      // (Ratting paths no longer wait for finalisation, avoid running FTP connections at the same time as queries leading to competition and retreat)

      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(_isCut ? L10n.of(context).msg05d3c93c : L10n.of(context).msgb7e3a1c2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      debugPrint('Error pasting remote to remote: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e.toString().contains('Cancelled') ? L10n.of(context).msga45bac47 : L10n.of(context).e1(e)),
            backgroundColor: e.toString().contains('Cancelled') ? null : Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      try {
        await sourceClient.disconnect();
      } catch (_) {}
      // Clean up temp directory
      try {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      } catch (_) {}
      progressNotifier.value = null;
      if (clearAfterPaste) _clearActiveClipboard();
      // Accurately refresh the target's remote tab to avoid contamination of the whole active panel.
      await loadDirectoryForTab(targetTabIndex, currentPath, showLoading: false, clearCache: true);
      // Cutting operation: refreshing remote source directory._clearActiveClipboard() _isCut/_remoteClipboardItes,
      // R2r WasCut/r 2rConn/r2SourceDir.
      if (r2rWasCut && r2rConn != null) {
        for (int i = 0; i < _tabs.length; i++) {
          if (_tabs[i].isRemote && _tabs[i].currentPath == r2rSourceDir) {
            try {
              final tabClient = createRemoteClient(_tabs[i].remoteConnection!);
              await tabClient.connect();
              _tabs[i].remoteClient = tabClient;
              await loadDirectoryForTab(i, r2rSourceDir, showLoading: false, clearCache: true);
            } catch (e) {
              debugPrint('Failed to refresh remote source tab: $e');
            }
            break;
          }
        }
        // Broadcasting to full screen RemoteExplorerScreen (non-tab) to update the current directory,
        // Avoid "Remaining from original file / Loss of page after return".
        _remoteSourceChangedController.add(RemoteSourceChanged(r2rConn, r2rSourceDir));
      }
      activeTab.isLoading = false;
      _isPasting = false;
      // Reset delabelling: scheduleRemoteRefreshAfterUpload is required even if transmission is cancelled
      // Implement at least one update to clean up the remaining temporary file displays in the directory.
      _isOperationCancelled = false;
      notifyListeners();
      // Move rename with server, do not produce service-end temporary files and do not need a finalize refresher.
      if (!sameServerCut) {
        // Uploading back-up server may delay clearing temporary files and repaint again to ensure UI is clean.
        // Note: This must be started after _isPasting=false, otherwise the backstage rounder will be triggered by _IsPastining
        // Still true and exited immediately, causing UI to not automatically refresh.
        scheduleRemoteRefreshAfterUpload(
          currentPath,
          targetTabIndex,
          targetName: lastUploadedName ?? '',
          expectedSize: lastUploadedSize,
        );
      }
    }
  }

  /// Determines whether two remote connections are directed to the same server (with protocol/host/port/username).
  /// rootPath may be different (a different mount root for the same server) still considered to be the same as the server.
  /// Because rename moves only between any two paths on the same server.
  bool _isSameRemoteConnection(NetworkConnectionModel a, NetworkConnectionModel b) {
    return a.type == b.type &&
        a.host == b.host &&
        a.port == b.port &&
        a.username == b.username;
  }

  Future<RemoteClient?> _createRemoteClient(NetworkConnectionModel conn) async {
    // Assue #83: The source of cross-server replication also takes the authority plant to avoid GET bypassing SOCKS5.
    try {
      return createRemoteClient(conn);
    } catch (e) {
      debugPrint('Unsupported remote connection for copy: $e');
      return null;
    }
  }

  /// Recursively counts files in a remote directory (requires listDirectory calls).
  Future<int> _countRemoteFiles(RemoteClient client, String remotePath) async {
    try {
      final items = await client.listDirectory(remotePath);
      int count = 0;
      for (final item in items) {
        if (item.isDirectory) {
          count += await _countRemoteFiles(client, item.path);
        } else {
          count += 1;
        }
      }
      return count;
    } catch (_) {
      return 0;
    }
  }

  /// Number of real files and total bytes in the statistical remote directory.
  /// Return (fileCount, totalBytes).
  /// But only once before transmission, in exchange for the accuracy of the progress denominator.
  Future<({int fileCount, int totalBytes})> _countRemoteFilesAndBytes(
    RemoteClient client, String remotePath) async {
    try {
      final items = await client.listDirectory(remotePath);
      int count = 0;
      int bytes = 0;
      for (final item in items) {
        if (item.isDirectory) {
          final r = await _countRemoteFilesAndBytes(client, item.path);
          count += r.fileCount;
          bytes += r.totalBytes;
        } else {
          count += 1;
          bytes += item.size;
        }
      }
      return (fileCount: count, totalBytes: bytes);
    } catch (_) {
      return (fileCount: 0, totalBytes: 0);
    }
  }

  /// Multi-file pasted boundary and distribution. Only client.supportsConcurrentUpload is true
  /// Protocol (WebDAV / OpenList Host Agent) and unopened "single file sequential transfer" settings:
  /// Waiting for "local->server-> web disk" to overlap multiple files, avoiding the last file from finishing the webpad,
  /// Local-> server bandwidth starts next when free.
  /// Take 4 is the compromise between "full overlap" and "not crushing cell phone / OpenList agent".
  static const int _kMaxConcurrentUploads = 4;


  /// Recursive collection of all foliage files from local directory subtrees (remained files with restricted sources), writing to [jobs],
  /// All remote directory paths that need to be created are written in [dirs]. Collection stage without any uploading,
  /// Caller then consolidates the directory and uploads it in order to fill up multiple files.
  Future<void> _collectLocalUploadJobs(
    RemoteClient client,
    String localDirPath,
    String remoteDirPath,
    List<_UploadJob> jobs,
    List<String> dirs, {
    bool? bypassUseRoot,
  }) async {
    dirs.add(remoteDirPath);
    // Restricted directory: listSync intercepted by FUSE and uploaded after shell listFiles
    if (bypassUseRoot != null && _needsBypass(localDirPath)) {
      final children =
          await RootShizukuService.listFiles(localDirPath, useRoot: bypassUseRoot);
      for (final child in children) {
        if (_isOperationCancelled) throw Exception('Cancelled');
        final remotePath = _buildRemotePath(remoteDirPath, child.name);
        if (child.isDirectory) {
          await _collectLocalUploadJobs(client, child.path, remotePath, jobs, dirs,
              bypassUseRoot: bypassUseRoot);
        } else {
          final staged = await _stageRestrictedFile(child.path, bypassUseRoot);
          jobs.add(_UploadJob(
            name: child.name,
            localPath: staged,
            remotePath: remotePath,
            size: child.size,
            stagedPath: staged,
          ));
        }
      }
      return;
    }
    final localDir = Directory(localDirPath);
    final items = localDir.listSync();
    for (final item in items) {
      if (_isOperationCancelled) throw Exception('Cancelled');
      final name = p.basename(item.path);
      final remotePath = _buildRemotePath(remoteDirPath, name);
      if (item is Directory) {
        await _collectLocalUploadJobs(client, item.path, remotePath, jobs, dirs,
            bypassUseRoot: bypassUseRoot);
      } else if (item is File) {
        int fileSize = 0;
        try {
          fileSize = item.lengthSync();
        } catch (_) {}
        jobs.add(_UploadJob(
          name: name,
          localPath: item.path,
          remotePath: remotePath,
          size: fileSize,
        ));
      }
    }
  }

  /// bounded and uploaded: load files in [jobs] to a maximum of [_kMaxConcurrentUploads] simultaneously
  /// Upload to [client]. Only when client.supportsConcurrentUpload is true and not user
  /// When the "single file transmission" is opened simultaneously; any of the following cases are individually assigned (old act, guarantee)
  /// SFTP / FTP & SMB single connection protocol secure:
  /// * Single connection protocol (not supported and uploaded);
  /// *Stable (single file order) mode of transmission has been activated in the settings -- every file is dropped immediately.
  /// To the server, file completed at the time of network break is not lost (peak speed gives stability).
  ///
  /// [onFileProgress] docked with emitProgress in _pastocalToRemote, by
  /// [_UploadProgressTracker] Aggregation multi-file progress with release. Restricted source temporary file in final
  /// Re-cleanup, same as old.
  Future<void> _runUploadJobs(
    RemoteClient client,
    List<_UploadJob> jobs, {
    required void Function(String name, int size, double prog, String key)
        onFileProgress,
    void Function(String name, int size)? onJobDone,
  }) async {
    if (jobs.isEmpty) return;

    Future<void> runOne(_UploadJob j) async {
      // Key uses the only target path: same name files for different subdirectories will not be treated as identical aggregators.
      final key = j.remotePath;
      onFileProgress(j.name, j.size, 0.0, key);
      try {
        await client.uploadFile(j.localPath, j.remotePath, (prog) {
          onFileProgress(j.name, j.size, prog, key);
        });
        // 1.0: The end frame of the individual agreement uploadFile is not accurate 1.0.
        // The file will always remain in tracker's trail, and the outer progress bar is stuck at 99%.
        // Touch is no-op, repeat security.
        onFileProgress(j.name, j.size, 1.0, key);
        // After each file has been uploaded successfully, the upper level is notified (to track the last upload).
        // For OpenList proxy finalize interrogation test. And send "last"
        // It's done. Any uploading file triggers a refresher, as expected.
        onJobDone?.call(j.name, j.size);
      } finally {
        if (j.stagedPath != null) {
          try {
            File(j.stagedPath!).delete();
          } catch (_) {}
        }
      }
    }

    if (!client.supportsConcurrentUpload ||
        PreferencesService.getTransferSequentialMode()) {
      // Single connection protocol, or the user chooses "Stable" mode: strict stringing.
      // uploadFile returns each file in sequence mode, which means that the server is confirmed on a falling disk.
      // Keep progress and data on completed files at the time of interruption (Issue #83 user feedback scene).
      for (final j in jobs) {
        if (_isOperationCancelled) throw Exception('Cancelled');
        await runOne(j);
      }
      return;
    }

    // Unstated HTTP protocol (WebDAV / OpenList): Multi-file simultaneous distribution, overlapping waiting.
    int cursor = 0;
    Object? firstError;
    Future<void> worker() async {
      while (true) {
        if (_isOperationCancelled) return;
        final i = cursor;
        if (i >= jobs.length) return;
        cursor = i + 1; // Single line Dart reading + self-increment atom without locking
        final j = jobs[i];
        try {
          await runOne(j);
        } catch (e) {
          if (firstError == null) {
            firstError = e;
            // One failure suspends the rest of the upload: chancel will let WebDAV.uploadFile detect
            // isCancelled and interrupt bottom block to avoid residual half-section/ continued meaningless transmission.
            client.cancel();
            _isOperationCancelled = true;
          }
          return;
        }
        if (_isOperationCancelled) return;
      }
    }

    final n = jobs.length < _kMaxConcurrentUploads
        ? jobs.length
        : _kMaxConcurrentUploads;
    final workers = [for (int w = 0; w < n; w++) worker()];
    await Future.wait(workers);
    if (firstError != null) throw firstError!;
  }

  /// Recursive uploads the entire local directory to remote (for normal copying/ paste, non-encryption sync).
  ///
  /// v3.7.8 Amend to read as follows: first flattened collection of leaf files for the entire sub-tree, unified construction of all directories, again sex
  /// bounded and uploaded (WebDAV / OpenList only supported and sent by clients; rest of line back).
  /// This way "local->server-> web disk" waits to overlap multiple files, significantly reducing the total time taken for multiple files
  /// (OpenList) This is particularly evident in the proxy mode: a single file PUT will not return until it transmits the data to the web disk.
  /// Serials will be free with a lot of local->server bandwidth.
  Future<void> _uploadLocalDirectory(
    RemoteClient client,
    String localDirPath,
    String remoteDirPath, {
    void Function(String fileName)? onFileStart,
    void Function(String fileName, int fileSize, double progress, String key)?
        onFileProgress,
    void Function(String name, int size)? onJobDone,
    bool? bypassUseRoot,
  }) async {
    final jobs = <_UploadJob>[];
    final dirs = <String>[];
    await _collectLocalUploadJobs(client, localDirPath, remoteDirPath, jobs, dirs,
        bypassUseRoot: bypassUseRoot);
    for (final d in dirs) {
      if (_isOperationCancelled) throw Exception('Cancelled');
      await client.createDirectory(d);
    }
    if (jobs.isEmpty) return;
    final startedKeys = <String>{};
    await _runUploadJobs(client, jobs,
        onFileProgress: (name, size, prog, key) {
      if (startedKeys.add(key)) onFileStart?.call(name);
      onFileProgress?.call(name, size, prog, key);
    }, onJobDone: onJobDone);
  }

  /// The number of files and total bytes (shell listFiles instead of Dart) in the statistically restricted directory,
  /// For uploading progress denominator correction.
  Future<List<int>> _countRestrictedFilesAndBytes(String path, bool useRoot) async {
    int count = 0;
    int bytes = 0;
    final children = await RootShizukuService.listFiles(path, useRoot: useRoot);
    for (final child in children) {
      if (child.isDirectory) {
        final r = await _countRestrictedFilesAndBytes(child.path, useRoot);
        count += r[0];
        bytes += r[1];
      } else {
        count += 1;
        bytes += child.size;
      }
    }
    return [count, bytes];
  }

  /// Recursive download of the entire remote directory to local (for normal copying/ paste, non-categorized sync).
  Future<void> _downloadRemoteDirectory(
    RemoteClient client,
    String remoteDirPath,
    String localDirPath, {
    void Function(String fileName)? onFileStart,
    void Function(String fileName, int fileSize, double progress)? onFileProgress,
  }) async {
    final List<RemoteFileItem> remoteItems = await client.listDirectory(remoteDirPath);
    // Self-direction detection: individual SMB server executes "file path" list returns the file itself
    // (Parent path cannot be a subpath, so entry path is self-directed on the same path as the one examined).
    // remoteDirPath is actually a file, not a directory - if processed as a directory, the same folder will be created first
    // The file is then copied into an "X/X" nest (a remote copy of the occasional creation of a folder with the same name,
    // The file is hidden in the history of Bug.
    RemoteFileItem? selfItem;
    for (final it in remoteItems) {
      if (!it.isDirectory && _sameRemotePath(it.path, remoteDirPath)) {
        selfItem = it;
        break;
      }
    }
    if (selfItem != null) {
      // References to closed packages: Closed package capture variables are not involved in type upgrades and selfItem is still empty.
      final self = selfItem;
      onFileStart?.call(self.name);
      onFileProgress?.call(self.name, self.size, 0.0);
      await client.downloadFile(self.path, localDirPath, (prog) {
        onFileProgress?.call(self.name, self.size, prog);
      });
      return;
    }
    final localDir = Directory(localDirPath);
    if (!localDir.existsSync()) {
      localDir.createSync(recursive: true);
    }
    for (final item in remoteItems) {
      if (_isOperationCancelled) throw Exception('Cancelled');
      final destPath = p.join(localDirPath, item.name);
      if (item.isDirectory) {
        // Embedded limiter: The directory cannot be built/cuffed to the file path when local files of the same name already exist.
        if (File(destPath).existsSync()) {
          debugPrint('Skipping remote directory download: a file with the same name already exists at $destPath');
          continue;
        }
        await _downloadRemoteDirectory(client, item.path, destPath,
            onFileStart: onFileStart, onFileProgress: onFileProgress);
      } else {
        // Embedded limiter: file cannot be downloaded when a local folder with the same name already exists
        // "X/X" nesting. Skip the file.
        if (Directory(destPath).existsSync()) {
          debugPrint('Skipping remote file download: a folder with the same name already exists at $destPath');
          continue;
        }
        onFileStart?.call(item.name);
        onFileProgress?.call(item.name, item.size, 0.0);
        await client.downloadFile(item.path, destPath, (prog) {
          onFileProgress?.call(item.name, item.size, prog);
        });
      }
    }
  }

  /// Remote path comparison (neglecting top-end blanks and end slash). Parent paths cannot be subpaths.
  /// "So the entry path = the directory path examined" i. e. list returns itself (this path is actually a file).
  static bool _sameRemotePath(String a, String b) {
    String norm(String s) {
      var out = s.trim();
      while (out.length > 1 && out.endsWith('/')) {
        out = out.substring(0, out.length - 1);
      }
      return out;
    }

    return norm(a) == norm(b);
  }

  // == sync, corrected by elderman ==

  /// the longest public directory prefix to calculate a local file path (relative benchmark for mirror synchronization).
  /// Path separated by '/' (Android local path).
  static String longestCommonDir(List<String> paths) {
    if (paths.isEmpty) return '';
    if (paths.length == 1) return _localDirname(paths.first);
    final split = paths.map((s) => s.split('/')).toList();
    final first = split.first;
    int common = 0;
    for (int i = 0; i < first.length; i++) {
      final seg = first[i];
      bool ok = true;
      for (int j = 1; j < split.length; j++) {
        if (split[j].length <= i || split[j][i] != seg) {
          ok = false;
          break;
        }
      }
      if (!ok) break;
      common++;
    }
    return first.sublist(0, common).join('/');
  }

  static String _localDirname(String path) {
    final idx = path.lastIndexOf('/');
    if (idx <= 0) return idx == 0 ? '/' : '';
    return path.substring(0, idx);
  }

  static String _localBasename(String path) {
    final idx = path.lastIndexOf('/');
    return idx >= 0 ? path.substring(idx + 1) : path;
  }

  /// Relative path of local files relative to [base] (separated by '/').
  static String _localRelative(String file, String base) {
    if (base.isEmpty) return file;
    final f = file.split('/');
    final b = base.split('/');
    int i = 0;
    while (i < f.length && i < b.length && f[i] == b[i]) {
      i++;
    }
    return f.sublist(i).join('/');
  }

  /// parent directory for remote path (separated by '/', circumventing platform context differences).
  static String _remoteDirname(String remotePath) {
    final idx = remotePath.lastIndexOf('/');
    if (idx <= 0) return '/';
    return remotePath.substring(0, idx);
  }

  static String _remoteBasename(String remotePath) {
    final idx = remotePath.lastIndexOf('/');
    return idx >= 0 ? remotePath.substring(idx + 1) : remotePath;
  }

  /// Collapse remote directory baseline with relative path (rel separated by '/').
  static String _joinRemote(String base, String rel) {
    final b = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    final r = rel.startsWith('/') ? rel.substring(1) : rel;
    if (r.isEmpty) return b.isEmpty ? '/' : b;
    return '$b/$r';
  }

  int _localFileSize(String path) {
    try {
      return File(path).lengthSync();
    } catch (_) {
      return -1;
    }
  }

  bool _isAlreadyExistsError(Object e) {
    final s = e.toString().toLowerCase();
    return s.contains('405') ||
        s.contains('301') ||
        s.contains('already exist') ||
        s.contains('exists') ||
        s.contains('550');
  }

  //Creates a remote directory (paragraph by paragraph, already in existence) etc.
  Future<void> _ensureRemoteDir(RemoteClient client, String serverDirPath) async {
    var clean = serverDirPath;
    if (!clean.startsWith('/')) clean = '/$clean';
    final parts = clean.split('/').where((s) => s.isNotEmpty).toList();
    String cur = '';
    for (final part in parts) {
      cur = cur.isEmpty ? '/$part' : '$cur/$part';
      try {
        await client.createDirectory(cur);
      } catch (e) {
        if (_isAlreadyExistsError(e)) continue;
        rethrow;
      }
    }
  }

  /// List remote directory (with cache to avoid duplication of requests).
  Future<List<RemoteFileItem>> _listRemoteDirCached(
    RemoteClient client,
    String dir,
    Map<String, List<RemoteFileItem>> cache,
  ) async {
    if (cache.containsKey(dir)) return cache[dir]!;
    try {
      final items = await client.listDirectory(dir);
      cache[dir] = items;
      return items;
    } catch (_) {
      cache[dir] = const <RemoteFileItem>[];
      return const <RemoteFileItem>[];
    }
  }

  /// Query remote file size; returns null.
  Future<int?> _remoteFileSize(
    RemoteClient client,
    String remoteFilePath,
    Map<String, List<RemoteFileItem>> cache,
  ) async {
    final parent = _remoteDirname(remoteFilePath);
    final name = _remoteBasename(remoteFilePath);
    final items = await _listRemoteDirCached(client, parent, cache);
    for (final it in items) {
      if (!it.isDirectory && it.name == name) return it.size;
    }
    return null;
  }

  /// Synchronize one or more "file level" units: Sync only those listed in [CategorySyncPair.localFiles]
  /// Actual encryption files (rather than folders) and maintaining their relative structure under a public local benchmark.
  /// - Psynchronous: Remote/locally exists and the same size skips transmission (repair "second sync failure").
  /// - Scissors: if a file has been synchronized (recorded) but a remote/local copy has been deleted, remove its cloud emblem record.
  Future<CategorySyncResult> syncCategoryPairs({
    required List<CategorySyncPair> pairs,
    SyncDirection direction = SyncDirection.localToRemote,
    required String categoryLabel,
    void Function(String status)? onStatus,
    void Function(String name, int size, double progress)? onProgress,
  }) async {
    await CategorySyncService.init();
    final syncedLocalPaths = <String>[];
    int transferredUnits = 0;
    _isOperationCancelled = false;

    final allRecords = CategorySyncService.getAllRecords();
    final keptRecords = <CategorySyncRecord>[];
    for (final r in allRecords) {
      if (r.category == categoryLabel) keptRecords.add(r);
    }
    final recordByLocal = <String, CategorySyncRecord>{};
    for (final r in keptRecords) {
      recordByLocal[r.localPath] = r;
    }

    void dropRecord(String localPath) {
      keptRecords.removeWhere((r) => r.localPath == localPath);
      recordByLocal.remove(localPath);
    }

    void upsertRecord(CategorySyncRecord rec) {
      keptRecords.removeWhere(
          (r) => r.localPath == rec.localPath && r.toRemote == rec.toRemote);
      keptRecords.add(rec);
      recordByLocal[rec.localPath] = rec;
    }

    Future<void> persist() async {
      final remaining = <CategorySyncRecord>[];
      for (final r in allRecords) {
        if (r.category != categoryLabel) remaining.add(r);
      }
      remaining.addAll(keptRecords);
      await CategorySyncService.saveAllRecords(remaining);
    }

    for (final pair in pairs) {
      final parsed = _parseRemotePath(pair.remoteTargetPath);
      if (parsed == null) {
        onStatus?.call('Skipping invalid remote path: ${pair.remoteTargetPath}');
        continue;
      }
      final conn = _connectionById(parsed.connectionId);
      if (conn == null) {
        onStatus?.call('Remote connection not found: ${parsed.connectionId}');
        continue;
      }
      final localFiles =
          pair.localFiles.where((f) => !f.startsWith('remote://')).toList();
      final localDir = pair.localDir;
      if (localDir.isEmpty && localFiles.isEmpty) {
        continue;
      }
      final dirCache = <String, List<RemoteFileItem>>{};
      final client = FileManagerProvider.createRemoteClient(conn);
      try {
        await client.connect();

        if (direction == SyncDirection.localToRemote ||
            direction == SyncDirection.bidirectional) {
          onStatus?.call('Syncing local → remote');
          for (final localFile in localFiles) {
            if (_isOperationCancelled) throw Exception('Cancelled');
            final name = _localBasename(localFile);
            final rel = _localRelative(localFile, localDir);
            final remoteFilePath = _joinRemote(parsed.remotePath, rel);
            final localSize = _localFileSize(localFile);
            final remoteSize =
                await _remoteFileSize(client, remoteFilePath, dirCache);
            final rec = recordByLocal[localFile];
            // Remote copy has been deleted - > Undo old records, re-upload (no more skipping).
            // The original logic, "The remote copy is deleted and the record is discarded without retransmitting," leads to a remote directory deleting files.
            // Part class tip failed, part successful but not actually backed up.
            if (rec != null && remoteSize == null) {
              onStatus?.call('Remote copy deleted, backing up again: $name');
              dropRecord(localFile);
              // fall-through to upload
            }
            if (remoteSize != null && localSize >= 0 && remoteSize == localSize) {
              // It already exists and it's consistent-- keep the cloud on, skip the transmission.
              upsertRecord(CategorySyncRecord(
                category: categoryLabel,
                localPath: localFile,
                remotePath: '${pair.remoteTargetPath}/$rel',
                size: localSize,
                toRemote: true,
              ));
              syncedLocalPaths.add(localFile);
              continue;
            }
            await _ensureRemoteDir(client, _remoteDirname(remoteFilePath));
            onStatus?.call('Uploading $name');
            onProgress?.call(name, localSize, 0.0);
            await client.uploadFile(localFile, remoteFilePath, (prog) {
              onProgress?.call(name, localSize, prog);
            });
            upsertRecord(CategorySyncRecord(
              category: categoryLabel,
              localPath: localFile,
              remotePath: '${pair.remoteTargetPath}/$rel',
              size: localSize,
              toRemote: true,
            ));
            syncedLocalPaths.add(localFile);
          }
        }

        if (direction == SyncDirection.remoteToLocal ||
            direction == SyncDirection.bidirectional) {
          onStatus?.call('Syncing remote → local');
          // Download only the file formats identified by this category (same as scan filters) and do not sync with other file formats in the directory.
          final categoryFilter = FileUtils.categoryFileFilter(categoryLabel);
          Future<void> downloadDir(String remoteDir, String localDest, String relAcc) async {
            if (_isOperationCancelled) throw Exception('Cancelled');
            final localDirObj = Directory(localDest);
            if (!localDirObj.existsSync()) {
              try {
                localDirObj.createSync(recursive: true);
              } catch (_) {}
            }
            final List<RemoteFileItem> items =
                await _listRemoteDirCached(client, remoteDir, dirCache);
            for (final item in items) {
              if (_isOperationCancelled) throw Exception('Cancelled');
              final destPath = p.join(localDest, item.name);
              final rel = relAcc.isEmpty ? item.name : '$relAcc/${item.name}';
              if (item.isDirectory) {
                await downloadDir(item.path, destPath, rel);
                continue;
              }
              // Skip files that are not formatted in this category (e.g., non-sync video/file for a image type).
              if (!categoryFilter(item.name)) continue;
              final rec = recordByLocal[destPath];
              final localExists = File(destPath).existsSync();
              if (rec != null && !localExists) {
                onStatus?.call('Deleted locally, removing cloud badge: ${item.name}');
                dropRecord(destPath);
                continue;
              }
              final localSize = _localFileSize(destPath);
              if (localExists && localSize >= 0 && item.size == localSize) {
                upsertRecord(CategorySyncRecord(
                  category: categoryLabel,
                  localPath: destPath,
                  remotePath: '${pair.remoteTargetPath}/$rel',
                  size: item.size,
                  toRemote: false,
                ));
                syncedLocalPaths.add(destPath);
                continue;
              }
              onStatus?.call('Downloading ${item.name}');
              onProgress?.call(item.name, item.size, 0.0);
              await client.downloadFile(item.path, destPath, (prog) {
                onProgress?.call(item.name, item.size, prog);
              });
              upsertRecord(CategorySyncRecord(
                category: categoryLabel,
                localPath: destPath,
                remotePath: '${pair.remoteTargetPath}/$rel',
                size: item.size,
                toRemote: false,
              ));
              syncedLocalPaths.add(destPath);
            }
          }

          await downloadDir(parsed.remotePath, localDir, '');
        }
        transferredUnits++;
      } catch (e) {
        onStatus?.call('Sync failed: $e');
        await persist();
        rethrow;
      } finally {
        try {
          await client.disconnect();
        } catch (_) {}
      }
      await persist();
    }
    return CategorySyncResult(
      syncedLocalPaths: syncedLocalPaths,
      transferredUnits: transferredUnits,
      syncedCount: syncedLocalPaths.length,
    );
  }

  _ParsedRemotePath? _parseRemotePath(String path) {
    if (!path.startsWith('remote://')) return null;
    final uriPart = path.substring('remote://'.length);
    final sep = uriPart.indexOf('|');
    if (sep < 0) return null;
    return _ParsedRemotePath(
      connectionId: uriPart.substring(0, sep),
      remotePath: uriPart.substring(sep + 1),
    );
  }

  NetworkConnectionModel? _connectionById(String id) {
    final conns = NetworkConnectionsService.getConnections();
    for (final c in conns) {
      if (c.id == id) return c;
    }
    return null;
  }

  String _getUniquePath(String destPath, bool isDir) {
    if (isDir) {
      if (!Directory(destPath).existsSync()) return destPath;
      int counter = 1;
      String parent = p.dirname(destPath);
      String base = p.basename(destPath);
      while (true) {
        final candidate = p.join(parent, '$base ($counter)');
        if (!Directory(candidate).existsSync()) {
          return candidate;
        }
        counter++;
      }
    } else {
      if (!File(destPath).existsSync()) return destPath;
      int counter = 1;
      String parent = p.dirname(destPath);
      String ext = p.extension(destPath);
      String base = p.basenameWithoutExtension(destPath);
      while (true) {
        final candidate = p.join(parent, '$base ($counter)$ext');
        if (!File(candidate).existsSync()) {
          return candidate;
        }
        counter++;
      }
    }
  }

  String _getCopyUniquePath(String destPath, bool isDir) {
    String parent = p.dirname(destPath);
    if (isDir) {
      String base = p.basename(destPath);
      String copyBase = '$base (copy)';
      if (!Directory(p.join(parent, copyBase)).existsSync()) {
        return p.join(parent, copyBase);
      }
      int counter = 1;
      while (true) {
        final candidate = p.join(parent, '$copyBase ($counter)');
        if (!Directory(candidate).existsSync()) {
          return candidate;
        }
        counter++;
      }
    } else {
      String ext = p.extension(destPath);
      String base = p.basenameWithoutExtension(destPath);
      String copyBase = '$base (copy)';
      if (!File(p.join(parent, '$copyBase$ext')).existsSync()) {
        return p.join(parent, '$copyBase$ext');
      }
      int counter = 1;
      while (true) {
        final candidate = p.join(parent, '$copyBase ($counter)$ext');
        if (!File(candidate).existsSync()) {
          return candidate;
        }
        counter++;
      }
    }
  }

  void _updateSubsequentDestPaths(List<Map<String, dynamic>> items, int startIndex, String oldParentPath, String newParentPath) {
    for (int j = startIndex; j < items.length; j++) {
      final subDest = items[j]['destPath'] as String;
      if (p.isWithin(oldParentPath, subDest) || subDest == oldParentPath) {
        final relativePart = p.relative(subDest, from: oldParentPath);
        items[j]['destPath'] = p.join(newParentPath, relativePart);
      }
    }
  }

  // == sync, corrected by elderman == @elder_man
  //
  // Android 11+ FUSE layer to make app processes available for other applications
  // {data, obb} Files that are completely invisible (typeSync/existsSync/TH2PH/PMH3PH) failed.
  // It has nothing to do with whether or not to grant the system root privileges -- that's shell user permissions). The browsing layer is passed.
  // Root/Shizuku regularly lists these files in the /data/media/0 bottom path, but copy/uplinks
  // Dart IO, which led to "transmission failure: Local file not found".
  // shell command for uniform copying/uploading of restricted paths.

  /// Whether to be located in the FUSE restricted area (other applications of Android/data, Android/obb files).
  /// Homename directory app itself can read and write without needing to bypass.
  bool _isRestrictedAndroidPath(String path) {
    // isRestrictedPath congener: decoupling through variant markers before deciding to avoid variant paths
    // Dart IO triggers EACCES.
    path = stripRestrictedVariantMarkers(path);
    if (!path.startsWith('/storage/emulated/0/Android/')) return false;
    final sub = path.substring('/storage/emulated/0/Android/'.length).replaceAll(RegExp(r'/+$'), '');
    // Match data or data/... and obb or obb/...
    if (sub != 'data' && !sub.startsWith('data/') && sub != 'obb' && !sub.startsWith('obb/')) return false;
    // Your own external directory (e.g. Android/data/com.n1g31.z3nf113/cache) is normally accessible
    return !sub.startsWith('data/com.n1g31.z3nf113') && !sub.startsWith('obb/com.n1g31.z3nf113');
  }

  /// Whether to be Android/{data, obb} root directory itself (non-deep subpath).
  /// Root layer is almost impossible to be empty (including at least an application name directory) to distinguish between "ROM Interception"
  /// And "The directory is really empty."
  bool _isAndroidDataObbRoot(String path) {
    final normalized = path.replaceAll(RegExp(r'/+'), '/').replaceAll(RegExp(r'/+$'), '');
    return normalized == '/storage/emulated/0/Android/data' || normalized == '/storage/emulated/0/Android/obb';
  }

  /// Generate '/./' mutant path: '/storage/emulated/0/Android/data'->
  //ROM / '/storage/emulated/0/Android/./data'.vivo etc.
  /// /Android/{data, obb} FUSE/SELinux Interception based on path string matching insert '/./'
  /// Component may bypass the check (user validated by custom path of collection folder) ...
  /// Non-Android section path returns null.
  String? _androidDotVariantPath(String path) {
    const base = '/storage/emulated/0/Android/';
    final normalized = path.replaceAll(RegExp(r'/+'), '/');
    if (!normalized.startsWith(base)) return null;
    return '/storage/emulated/0/Android/./${normalized.substring(base.length)}';
  }

  /// Try to access restricted paths through SAF (system file selection)...
  /// List directly when authorized; returns null without authorization (it is up to the caller to decide whether or not to eject the authorization).
  Future<List<FileItemModel>?> _trySafAccess(String path) async {
    // Is it a data or obb?
    final isObb = path.contains('/Android/obb');
    final hasAccess = isObb
        ? (await SafAndroidDataService.getAndroidObbTreeUri()) != null
        : (await SafAndroidDataService.getAndroidDataTreeUri()) != null;
    if (!hasAccess) {
      debugPrint('[Z3nF113] SAF: no stored permission for $path');
      return null;
    }

    final marker = isObb ? '/storage/emulated/0/Android/obb' : '/storage/emulated/0/Android/data';
    String subPath = '';
    if (path.length > marker.length) {
      subPath = path.substring(marker.length).replaceAll(RegExp(r'^/+'), '');
    }

    debugPrint('[Z3nF113] SAF: listing subPath="$subPath" for $path');
    final items = await SafAndroidDataService.listAndroidDataSubDirViaSAF(
      subPath,
      showHiddenFiles: _showHiddenFiles,
      isObb: isObb,
    );
    return items;
  }

  /// Restricted path and invisible Dart IO (need to walk around shell).
  ///
  /// - Part ROM (FUSE with EACCES instead of ENOENT refused) is not returned
  /// `notFound`, but ** Direct drop ** `PathAccessException: Exists failed (errno 13)`.
  /// This must be captured: otherwise the sidewalks of copying/painting/uploading will collapse themselves and abnormally overboard
  /// Swallow as an ordinary failure.stat rejected per se
  /// The equivalent of "app process can't read" is determined to require a side street.
  bool _needsBypass(String path) {
    if (!_isRestrictedAndroidPath(path)) return false;
    try {
      return FileSystemEntity.typeSync(path) == FileSystemEntityType.notFound;
    } catch (_) {
      return true;
    }
  }

  /// Whether there are any entries in the first layer of the LDE (for reasonable verification of the results of sub-tree enumerations).
  /// Level 1 listSync returns conservatively when it fails (considered to be content - incomplete).
  bool _dirHasChildrenSync(String path) {
    try {
      return Directory(path).listSync(followLinks: false).isNotEmpty;
    } catch (_) {
      return true;
    }
  }

  /// Android/{data, obb} Restricted source on "FUSE metadata visible, content read blocked"
  /// Dart IO copy produces 0 bytes of target file and does not miss (lengthSync returns metadata size,
  //. This check compares the actual bytes of the target to the source metadata collected.
  /// Delete target and retreat from shell copyItem (bottom priority double jump + SAF roller) when inconsistent;
  /// copyItem has returned to the pure Shizuku scene and failed to read the true content.
  /// Effective only for restricted source paths. Note: Even if expectedSize<=0 (ROM fully intercepted resulting in stat
  //If the target is 0 bytes, it will be silent 0 byte.
  Future<void> _verifyAndRetryRestrictedCopy(
      String srcPath, String destPath, int expectedSize, bool? bypassUseRoot) async {
    if (bypassUseRoot == null) return;
    if (!_isRestrictedAndroidPath(srcPath)) return;
    try {
      final actual = await File(destPath).length();
      // Same size: Success
      if (expectedSize > 0 && actual == expectedSize) return;
      // The target already has real content (in very few cases where stat is not allowed/ returns 0)
      if (actual > 0) return;
    } catch (_) {
      return; // Target is not readable for an anomaly: assigned to existing processes at the upper level
    }
    // Target 0 byte or size does not match: Removed with shell (bottom priority)+SAF
    try {
      await File(destPath).delete();
    } catch (_) {}
    await RootShizukuService.copyItem(srcPath, destPath, useRoot: bypassUseRoot);
  }

  /// Parsing the execution mode available for restricted operations: root priority (full for both FUSE and bottom path)
  /// Permissions. Not based on current tab useRootMode -- User Navigator from Restricted Directory Copy to
  /// Normal directory paste, tab mode has been reset to false and Shizuku (bottom path) is misselected
  //_Other Organiser
  Future<bool?> _resolveBypassMode() async {
    final status = await RootShizukuService.checkStatus();
    final rootOk = status.isRootAvailable;
    final shizukuOk = status.isShizukuAvailable && status.shizukuPermissionGranted;
    if (rootOk) return true;
    if (shizukuOk) return false;
    return null;
  }

  /// Save restricted source files from shell `cp` to shared storage hidden directory `.nfile_temp`
  /// (app read and write by FUSE, root/ shell by FUSE path), returns app directly
  /// Read suspense path; for remote upload etc., you can only read the Dart File link. Caller
  /// Delete.
  ///
  /// No longer saved to getExternalStorageDirectories() (app External file directory):
  /// This path is mainly root/shell after writing at the bottom of /data/media/0, app by FUSE
  /// Read someone else's home file under your own external directory is denied, resulting in uploading
  /// "Local file not found". `.nfile_temp` Scheme and "open the restricted files directly."
  /// Suspended implementation (tested available) is fully consistent.
  Future<String> _stageRestrictedFile(String srcPath, bool useRoot) async {
    const stageDirPath = '/storage/emulated/0/.nfile_temp';
    final dir = Directory(stageDirPath);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    final stageName = 'z3nf113_stage_${DateTime.now().millisecondsSinceEpoch}_${p.basename(srcPath)}';
    final stagedPath = p.join(stageDirPath, stageName);
    await RootShizukuService.copyItem(srcPath, stagedPath, useRoot: useRoot);
    return stagedPath;
  }

  /// Reciprocal collection of all sub-items of the restricted directory (shell listFiles instead of Dart listSync)
  /// Append to itemsToProcess and add totalBytes.
  Future<void> _collectRestrictedDir(
    String srcPath,
    String topDestPath,
    List<Map<String, dynamic>> items,
    bool useRoot,
    int Function() getTotal,
    void Function(int) addTotal,
  ) async {
    final children = await RootShizukuService.listFiles(srcPath, useRoot: useRoot);
    for (final child in children) {
      final destPath = p.join(topDestPath, child.name);
      if (child.isDirectory) {
        items.add({'source': Directory(child.path), 'destPath': destPath, 'size': 0, 'isDir': true, 'restricted': true});
        await _collectRestrictedDir(child.path, destPath, items, useRoot, getTotal, addTotal);
      } else {
        addTotal(getTotal() + child.size);
        items.add({'source': File(child.path), 'destPath': destPath, 'size': child.size, 'isDir': false, 'restricted': true});
      }
    }
  }

  Future<void> _copyFileWithProgress(
    File source,
    File destination, {
    required Function(int chunkSize) onChunkCopied,
  }) async {
    final reader = source.openRead();
    final writer = destination.openWrite();

    // Progress notification current: thousands of times per second per 64KB and chunk at high speed reproduction
    // Callback - thousands of ValueNotifier notifications + progress object allocation, UI threads rebuilt and flooded.
    // Bytes do not accumulate: the chunk bytes between notifications are combined into a single callback (callers only + =).
    var pendingBytes = 0;
    final notifyWatch = Stopwatch()..start();
    // Wrote back pressure: IOSink.add only does not wait in the team and the source target is slow (internal storage - > SD/U disk)
    // Unfinished data will accumulate indefinitely in memory (ANR taking evidence as one of the causes of RssHwm - 1.2GB).
    // Every 4MB backlog flosh, limiting the buffer in transit to constant levels.
    var unflushedBytes = 0;
    const flushThreshold = 4 * 1024 * 1024;

    try {
      await for (final chunk in reader) {
        if (_isOperationCancelled) {
          await writer.close();
          if (await destination.exists()) {
            await destination.delete();
          }
          throw Exception('Cancelled');
        }
        writer.add(chunk);
        pendingBytes += chunk.length;
        unflushedBytes += chunk.length;
        if (unflushedBytes >= flushThreshold) {
          await writer.flush();
          unflushedBytes = 0;
        }
        if (notifyWatch.elapsedMilliseconds >= 100) {
          onChunkCopied(pendingBytes);
          pendingBytes = 0;
          notifyWatch.reset();
        }
      }
      if (pendingBytes > 0) {
        onChunkCopied(pendingBytes);
      }
    } finally {
      await writer.close();
    }
  }

  /// [toTrash] Following the existing default set up by the wastebin for null (delete confirmation window has been skipped)
  /// Behavior; non-null is based on the current window ticking state (tick = into wastebin, not tick = directly deleted).
  /// zip:// / remote / encrypted entity branches do not support wastebins and are not affected by this parameter.
  Future<void> deleteFile(String path, {bool? toTrash}) async {
    // Zip:// Entry delete: Remove and refresh from belonging zip rewrite (v2).
    if (path.startsWith('zip://')) {
      await deleteZipEntries([path]);
      return;
    }
    // Look up the file to check if it has a remote source
    final file = currentFiles.cast<FileItemModel?>().firstWhere(
      (f) => f?.path == path,
      orElse: () => null,
    );

    // If we're in a remote tab, always delete from the remote server
    // (covers both directly-browsed remote files and cached remote files)
    if (activeTab.isRemote && activeTab.remoteClient != null) {
      if (file == null) {
        debugPrint('Cannot delete $path: file not found in current list');
        return;
      }
      final remotePath = file.remoteSource?.path ?? file.path;
      // On the other hand, there is a need to go through a unified healer portal: when the backstage session is recycled, it automatically reconnects and tries again.
      // Instead of throwing the session out directly to the user.
      // cryptremote also walks here, but _rebuildRemoteCliet refuses to rebuild.
      try {
        await _withRemoteRetry<void>(
          activeTab,
          (client) => client.delete(remotePath, file.isDirectory),
          tag: 'delete',
        );
      } catch (e) {
        debugPrint('Error deleting remote file: $e');
        rethrow;
      }
      await loadDirectory(currentPath, showLoading: false, clearCache: true);
      return;
    }

    // Encrypt file delete: physically remove (bypassing the wastebin) when source is an encrypted entity. Delete non-disclosure,
    // No vault session gates ( "protective direction/undefined export impermissible") consistent with the deletion of ordinary files.
    if (!activeTab.isRemote) {
      final cryptSrc = await _analyzeCryptSource(path);
      if (cryptSrc.mount != null && cryptSrc.isEncrypted) {
        await _deletePhysical(cryptSrc.physical, isDir: cryptSrc.isDirectory);
        await refreshCryptMountPoints();
        await _refreshTabForPath(p.dirname(path));
        MediaProvider.instance?.pruneDeletedMediaPaths([path]);
        return;
      }
    }

    // Local file deletion
    try {
      if (toTrash ?? RecycleBinService.isEnabled()) {
        await RecycleBinService.moveToTrash(path, useRoot: useRootMode);
      } else {
        if (isRestrictedPath(path)) {
          await _deleteRestrictedItem(path);
        } else {
          final type = FileSystemEntity.typeSync(path);
          if (type == FileSystemEntityType.directory) {
            await Directory(path).delete(recursive: true);
          } else {
            await File(path).delete();
          }
        }
      }
      await loadDirectory(currentPath, showLoading: false, clearCache: true);
      // Locally removes and immediately informs the media to crop the list and avoids the remaining blank icon of the category page.
      MediaProvider.instance?.pruneDeletedMediaPaths([path]);
    } catch (e) {
      debugPrint('Error deleting file: $e');
      rethrow;
    }
  }

  Future<void> renameFile(String oldPath, String newName, [BuildContext? context]) async {
    // Zip:// (in a archive) rename: file change last name / directory change subtree prefix (v2 rewrite links).
    if (oldPath.startsWith('zip://')) {
      await renameZipEntry(oldPath, newName, context);
      return;
    }
    // Single name verification (unified entry for all branches): when the name contains a path separator such as '/'
    // p.join(dirname, name) spells out the embedded path (a.jpg ->a.jpg/a.jpg).
    // rename() failed because the parent directory does not exist, and then _renamewithFallback
    // Parent directory is really built and copyy goes in -- expressed as "auto create folders with the same name, files
    // Lies in a folder. Illegal names are rejected here directly, without access to any file system.
    final nameProblem = validateFileName(newName);
    if (nameProblem != null) {
      debugPrint('[Z3nF113] Rename rejected ($nameProblem): $newName');
      if (context != null && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(fileNameProblemText(L10n.of(context), nameProblem)),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    try {
      // Rename in encryption directory: a physical name needs to be reencrypted by configuration. Rename non-exposure content (pure encrypt)
      // (o) No safe meeting gates. Intercept only "real encrypted entities";
      // An explicit file (even if located in an encrypted mount point) goes below the raw logic.
      if (!activeTab.isRemote && !isRestrictedPath(oldPath)) {
        final cryptSrc = await _analyzeCryptSource(oldPath);
        if (cryptSrc.mount != null && cryptSrc.isEncrypted) {
          final parentPhysical = p.dirname(cryptSrc.physical);
          final newPhysicalName = cryptSrc.isDirectory
              ? cryptSrc.mount!.crypt.encryptDirName(newName)
              : cryptSrc.mount!.crypt.encryptFileName(newName);
          final newPhysical = p.join(parentPhysical, newPhysicalName);
          await _renameWithFallback(
            cryptSrc.isDirectory ? Directory(cryptSrc.physical) : File(cryptSrc.physical),
            newPhysical,
          );
          await refreshCryptMountPoints();
          await _refreshTabForPath(p.dirname(oldPath));
          _evictImageCache(oldPath);
          _evictImageCache(newPhysical);
          return;
        }
      }
      // Remote encryption renaming (cryptremote://): a password to encrypt by "filename/dirname".
      // Rename non-exposure content (pure fallback) and no safe meeting gates.
      if (activeTab.isCryptRemote && activeTab.remoteClient != null) {
        final mount = CryptStreamServer.instance.findRemoteMount(oldPath) ??
            await _buildRemoteMountForPath(oldPath);
        if (mount == null) {
          debugPrint('[Z3nF113] Remote encryption rename failed: mount point not found for $oldPath');
          return;
        }
        final file = currentFiles.where((f) => f.path == oldPath).firstOrNull;
        final isDir = file?.isDirectory ?? false;
        final serverOld = mount.virtualToRemoteServerPath(oldPath);
        final serverParent = p.dirname(serverOld);
        final encName = isDir
            ? mount.crypt.encryptDirName(newName)
            : mount.crypt.encryptFileName(newName);
        final serverNew =
            serverParent.endsWith('/') ? '$serverParent$encName' : '$serverParent/$encName';
        await activeTab.remoteClient!.rename(serverOld, serverNew);
        await loadDirectory(currentPath, showLoading: false, clearCache: true);
        _evictImageCache(oldPath);
        _evictImageCache(serverNew);
        return;
      }

      String finalNewPath;
      if (activeTab.isRemote && activeTab.remoteClient != null) {
        final newPath = '${p.url.dirname(oldPath)}/$newName';
        // Self-repair: automatically reconnect and try again when a session is recycled (old behavior can only exit the connection re-enter).
        await _withRemoteRetry<void>(
          activeTab,
          (client) => client.rename(oldPath, newPath),
          tag: 'rename',
        );
        finalNewPath = newPath;
      } else if (isRestrictedPath(oldPath)) {
        await RootShizukuService.renameItem(oldPath, newName, useRoot: useRootMode);
        finalNewPath = p.join(p.dirname(oldPath), newName);
      } else {
        final newPath = p.join(p.dirname(oldPath), newName);
        finalNewPath = newPath;
        // Conflict management: A target name exists and is different from itself, pops into a conflict dialogue box to avoid silent overlay/misuse.
        // Interactions that are consistent with other operations such as paste (overwrite/ reserve both / rename / cancel).
        if (context != null) {
          final targetType = FileSystemEntity.typeSync(newPath);
          final normalizedOld = p.normalize(oldPath);
          final normalizedNew = p.normalize(newPath);
          // a.jpg - > a.JPG: Android Simulation Storage (FUSE/sdcardfs)
          // The case is insensitive and the typeSync (newPath) accidentally hits the source file itself into a conflict box;
          // It's impossible to hit another file on a case-insensitive store with such a change of name.
          final isCaseOnlyRename = normalizedNew != normalizedOld &&
              normalizedNew.toLowerCase() == normalizedOld.toLowerCase();
          if (targetType != FileSystemEntityType.notFound &&
              normalizedNew != normalizedOld &&
              !isCaseOnlyRename) {
            final response = await ConflictDialog.show(
              context,
              fileName: newName,
              sourceFile: File(oldPath),
              destFile: File(newPath),
            );
            if (response == null ||
                response.result == ConflictResult.cancel ||
                response.result == ConflictResult.skip) {
              return; // User canceled, no renaming performed
            }
            if (response.result == ConflictResult.keepBoth) {
              finalNewPath = _getUniquePath(newPath, targetType == FileSystemEntityType.directory);
            } else if (response.result == ConflictResult.rename &&
                response.customName != null &&
                response.customName!.isNotEmpty) {
              // The user has entered an illegal name (including path separator, etc.) in the conflict dialog:
              // Prompt and abandon this renaming to avoid spelling the embedded path.
              final customProblem = validateFileName(response.customName!);
              if (customProblem != null) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                          fileNameProblemText(L10n.of(context), customProblem)),
                      backgroundColor: Colors.redAccent,
                      behavior: SnackBarBehavior.floating,
                    ),
                  );
                }
                return;
              }
              finalNewPath = p.join(p.dirname(oldPath), response.customName!);
            }
            // ConflictResult.overwrite: Keep finalNewPath = newPath, directly overwrite
          }
        }
        final type = FileSystemEntity.typeSync(oldPath);
        final FileSystemEntity entity = type == FileSystemEntityType.directory
            ? Directory(oldPath)
            : File(oldPath);
        final normalizedOld = p.normalize(oldPath);
        final normalizedFinal = p.normalize(finalNewPath);
        // Rename is used as a homogenous operation to keep the old case.
        // It takes a temporary two-step change of name to get the new case really settled.
        final isCaseOnlyRename = normalizedFinal != normalizedOld &&
            normalizedFinal.toLowerCase() == normalizedOld.toLowerCase();
        if (isCaseOnlyRename) {
          await _renameCasePreserving(entity, finalNewPath);
        } else {
          await _renameWithFallback(entity, finalNewPath);
        }
      }
      // Updates the tab (not global activeTab) corresponding to the directory where the renameed file is.
      // Avoids a dual-window refreshing the wrong panel so that the list/ thumbnail still shows old content (e.g. an old screenshot).
      await _refreshTabForPath(p.dirname(oldPath));
      // Clears the thumbnail cache of old and new paths to ensure that the thumbnails are updated immediately with real content after renaming.
      _evictImageCache(oldPath);
      _evictImageCache(finalNewPath);
    } catch (e) {
      debugPrint('Error renaming file: $e');
      rethrow;
    }
  }

  /// Refresh local tab with the specified directory path (priority matching); return to activeTab when no match tab is found.
  /// Accurately refresh the target panel after renaming/deleting, instead of blindly updating the global activeTab.
  Future<void> _refreshTabForPath(String dirPath) async {
    final normalized = p.normalize(dirPath);
    for (int i = 0; i < _tabs.length; i++) {
      if (!_tabs[i].isRemote && p.normalize(_tabs[i].currentPath) == normalized) {
        await loadDirectoryForTab(i, _tabs[i].currentPath, showLoading: false, clearCache: true, recordHistory: false);
        return;
      }
    }
    await loadDirectory(currentPath, showLoading: false, clearCache: true);
  }

  /// Remove thumbnails of the specified path from a global Flutter image cache and force next re-decoding,
  /// Avoid renaming/covering the list still shows old thumbnails (e. g. old screenshots).
  void _evictImageCache(String path) {
    try {
      PaintingBinding.instance.imageCache.evict(FileImage(File(path)));
    } catch (_) {}
  }

  static int _caseRenameCounter = 0;

  /// Only a.jpg->a.JPG is used for renaming different cases: on FUSE/sdcardfs, which is not sensitive to case size.
  /// Direct rename will be ignored as "same name change" and old case remains in the directory.
  /// Force the file system to create a new directory item after two steps of name change for the same directory, so that the new case can really be reached.
  Future<void> _renameCasePreserving(FileSystemEntity entity, String newPath) async {
    final oldPath = entity.path;
    final dir = p.dirname(oldPath);
    String tmp;
    do {
      _caseRenameCounter++;
      tmp = p.join(dir,
          '.z3nf113_case_${DateTime.now().microsecondsSinceEpoch}_$_caseRenameCounter.tmp');
    } while (FileSystemEntity.typeSync(tmp) != FileSystemEntityType.notFound);

    await _renameWithFallback(entity, tmp);
    // The entity path has been changed to tmp after rename with a new object for the second step
    final FileSystemEntity tmpEntity =
        FileSystemEntity.typeSync(tmp) == FileSystemEntityType.directory
            ? Directory(tmp)
            : File(tmp);
    try {
      await _renameWithFallback(tmpEntity, newPath);
    } catch (e) {
      // The second failed tries to roll back to the original name and avoids leaving .tmp leftover
      try {
        await _renameWithFallback(tmpEntity, oldPath);
      } catch (_) {}
      rethrow;
    }
  }

  /// Rename entity if rename() fails (over file system/path too long/authorities etc.),
  /// Back to Copy + Delete to ensure successful operation (consistent with system file manager behaviour).
  Future<void> _renameWithFallback(FileSystemEntity entity, String newPath) async {
    try {
      await entity.rename(newPath);
    } catch (e) {
      debugPrint('rename() failed, falling back to copy+delete: $e');
      // Back to Copy + Remove
      if (entity is File) {
        final srcFile = entity;
        // Embedded limiter: file copy must not be entered when the target path already exists in a directory with the same name
        // (that will form "folders/files of the same name")
        // Single, this is the last line of defense -- it's a direct error for the user to see failure.
        if (Directory(newPath).existsSync()) {
          throw Exception('A folder with the same name already exists: ${p.basename(newPath)}');
        }
        final parentDir = Directory(p.dirname(newPath));
        if (!parentDir.existsSync()) {
          await parentDir.create(recursive: true);
        }
        await srcFile.copy(newPath);
        try {
          await srcFile.delete();
        } catch (delErr) {
          debugPrint('Source delete after copy failed (rename fallback): $delErr');
        }
      } else if (entity is Directory) {
        final srcDir = entity;
        // Embedded limiter: The contents of the directory cannot be copied when the target path already exists by the same name.
        if (File(newPath).existsSync()) {
          throw Exception('A file with the same name already exists: ${p.basename(newPath)}');
        }
        final destDir = Directory(newPath);
        if (!destDir.existsSync()) {
          await destDir.create(recursive: true);
        }
        await _copyDirectory(srcDir, destDir);
        try {
          await srcDir.delete(recursive: true);
        } catch (delErr) {
          debugPrint('Source dir delete after copy failed (rename fallback): $delErr');
        }
      }
    }
  }

  bool get currIsRemote => activeTab.isRemote && activeTab.remoteClient != null;

  /// Build a remote path joining current [dir] with [name] using '/' separator.
  String _buildRemotePath(String dir, String name) {
    final base = dir.endsWith('/') ? dir : '$dir/';
    return '$base$name';
  }

  /// Reason for the last "New File/Folder" failure. Restricted directory (other application Android/{data, obb})
  //shell/SAF may be rejected by the system. Past provider only returns null, UI without any feedback.
  /// Demonstrated as "the point of the new one is completely non-responsive." Now let's go through the UI display and make it easier for users to check out their own feedback.
  /// Success will be complete.
  String? _lastCreateError;
  String? get lastCreateError => _lastCreateError;

  Future<String?> createFolder(String name) async {
    _lastCreateError = null;
    // V1 Crop: zip:// (browsing in a archive) read-only, does not support the creation of new folders in a compact package.
    if (activeTab.isZipView) {
      _lastCreateError = 'Creating items inside archives is not supported yet';
      return null;
    }
    // Single name verification: p.join spells the embedded path when a name contains '/'
    // Creates an intermediate directory (a/b-> to create a folder, with b) and renames
    // Links to the same source. The entrance is denied directly.
    final nameProblem = validateFileName(name);
    if (nameProblem != null) {
      _lastCreateError = 'Invalid name: must not contain path separators such as / or \\';
      return null;
    }
    try {
      // New folder for remote encryption (cryptremote://): directory names have to be encrypted as passwords
      if (activeTab.isCryptRemote && activeTab.remoteClient != null) {
        if (!await _ensureVaultSession(null)) return null;
        final mount = CryptStreamServer.instance.findRemoteMount(currentPath) ??
            await _buildRemoteMountForPath(currentPath);
        if (mount == null) return null;
        final serverParent = mount.virtualToRemoteServerPath(currentPath);
        final encName = mount.crypt.encryptDirName(name);
        final serverNew =
            serverParent.endsWith('/') ? '$serverParent$encName' : '$serverParent/$encName';
        await activeTab.remoteClient!.createDirectory(serverNew);
        await loadDirectory(currentPath, showLoading: false, clearCache: true);
        return name;
      }
      String finalName = name;
      final targetPath = currIsRemote ? _buildRemotePath(currentPath, name) : p.join(currentPath, name);
      // The restricted directory (other application Android/{data, obb}) cannot be accessed by dart:io (FUSE refused access).
      // typeSync will be swallowed in silence by the outer layer catch resulting in the creation of "ineffectual" and skipping a name check.
      // Go directly to SAF/root to create. Rename is handled naturally by the bottom (DocumentsContract drop an anomaly / shell).
      if (!currIsRemote && !isRestrictedPath(currentPath) && FileSystemEntity.typeSync(targetPath) != FileSystemEntityType.notFound) {
        final uniquePath = _getUniquePath(targetPath, true);
        finalName = p.basename(uniquePath);
      }
      if (currIsRemote && activeTab.remoteClient != null) {
        final remotePath = _buildRemotePath(currentPath, finalName);
        // Healing: Automatically reconnect and try again when the session is recycled.
        await _withRemoteRetry<void>(
          activeTab,
          (client) => client.createDirectory(remotePath),
          tag: 'createFolder',
        );
      } else if (isRestrictedPath(currentPath)) {
        await RootShizukuService.createFolder(currentPath, finalName, useRoot: useRootMode);
      } else {
        final newPath = p.join(currentPath, finalName);
        await Directory(newPath).create();
      }
      // Add new folders to the list incrementally and avoid 1-2 seconds delay in reloading the directory
      final newItem = FileItemModel.fromCustom(
        path: p.join(currentPath, finalName),
        isDirectory: true,
        size: 0,
        modified: DateTime.now(),
      );
      final cur = List<FileItemModel>.from(activeTab.currentFiles);
      cur.insert(0, newItem);
      activeTab.currentFiles = cur;
      notifyListeners();
      return finalName;
    } catch (e, st) {
      // The old code reads 'Errors in creating folders: {e} (missing $) The true anomaly will never be printed.
      // It's also a direct cause of the failure to find out why the new restricted directories were created.
      debugPrint('Error creating folder: $e');
      debugPrint('Stack trace: $st');
      _lastCreateError = e.toString();
      return null;
    }
  }

  /// Automatically open the folder when new folder is successfully created (local/ remote consistency; remote encryption directory by
  /// createFolder internal refreshs the original directory and the cryptographic complex structure is not automatically entered)
  Future<void> openCreatedFolder(String createdName) async {
    if (!_autoOpenCreatedFolder || activeTab.isCryptRemote) return;
    final parent = activeTab.currentPath;
    final newPath = currIsRemote
        ? _buildRemotePath(parent, createdName)
        : p.join(parent, createdName);
    await loadDirectory(newPath);
  }

  Future<String?> createFile(String name) async {
    _lastCreateError = null;
    // V1 Crop: zip:// (browsing in a archive) read-only and does not support the creation of new files in a compact package.
    if (activeTab.isZipView) {
      _lastCreateError = 'Creating items inside archives is not supported yet';
      return null;
    }
    // Single name verification: same as createFolder to prevent embedded paths from creating intermediate directories.
    final nameProblem = validateFileName(name);
    if (nameProblem != null) {
      _lastCreateError = 'Invalid name: must not contain path separators such as / or \\';
      return null;
    }
    try {
      String finalName = name;
      final targetPath = currIsRemote ? _buildRemotePath(currentPath, name) : p.join(currentPath, name);
      // Restricted directory (other applications Android/{data, obb} dart: I can't stat, skip name check to go straight to SAF/ root.
      if (!currIsRemote && !isRestrictedPath(currentPath) && FileSystemEntity.typeSync(targetPath) != FileSystemEntityType.notFound) {
        final uniquePath = _getUniquePath(targetPath, false);
        finalName = p.basename(uniquePath);
      }
      if (currIsRemote && activeTab.remoteClient != null) {
        final remotePath = _buildRemotePath(currentPath, finalName);
        // Healing: Automatically reconnect and try again when the session is recycled.
        await _withRemoteRetry<void>(
          activeTab,
          (client) => client.createFile(remotePath),
          tag: 'createFile',
        );
      } else if (isRestrictedPath(currentPath)) {
        await RootShizukuService.createFile(currentPath, finalName, useRoot: useRootMode);
      } else {
        final newPath = p.join(currentPath, finalName);
        await File(newPath).create();
      }
      // Add new files to the list in incremental quantities
      final newItem = FileItemModel.fromCustom(
        path: p.join(currentPath, finalName),
        isDirectory: false,
        size: 0,
        modified: DateTime.now(),
      );
      final cur = List<FileItemModel>.from(activeTab.currentFiles);
      cur.add(newItem);
      activeTab.currentFiles = cur;
      notifyListeners();
      return finalName;
    } catch (e, st) {
      debugPrint('Error creating file: $e');
      debugPrint('Stack: $st');
      _lastCreateError = e.toString();
      return null;
    }
  }

  Future<void> updateFileInList(String filePath) async {
    try {
      final file = File(filePath);
      if (await file.exists()) {
        final stat = await file.stat();
        bool updated = false;
        for (var tab in _tabs) {
          final index = tab.currentFiles.indexWhere((item) => item.path == filePath);
          if (index != -1) {
            final oldItem = tab.currentFiles[index];
            tab.currentFiles[index] = FileItemModel(
              entity: oldItem.entity,
              name: oldItem.name,
              path: oldItem.path,
              isDirectory: oldItem.isDirectory,
              size: stat.size,
              modified: stat.modified,
            );
            updated = true;
          }
        }
        if (updated) {
          notifyListeners();
        }
      }
    } catch (e) {
      debugPrint('Error updating file in list: $e');
    }
  }

  Future<void> createArchive({
    required String archiveName,
    required String format,
    required int compressionLevel,
    String? password,
    int? splitSizeMB,
    required bool deleteSource,
    required bool separateArchives,
    List<String>? targetPaths,
    BuildContext? context,
  }) async {
    final paths = targetPaths ?? (selectedPaths.isNotEmpty ? selectedPaths.toList() : [currentPath]);
    // V1 Crop: zip:// (browsing in archives) read-only, not supporting the recompression of archive entries to compressed packets
    // Inside (virtual path unable to participate in real compression).
    if (paths.any((p) => p.startsWith('zip://'))) return;

    // Pure Shizuku if the compression source is located in another application of Android/{data, obb}, dart:io cannot read,
    // Download to local temporary directory by SAF before startCompression spawn isolate
    // isolate process; compression complete (at deleteSource) by isolate deletes a copy of the temporary source and the true restricted source remains unchanged.
    List<String> effectivePaths = paths;
    if (!useRootMode) {
      final restrictedSources = paths.where(_isRestrictedAndroidPath).toList();
      if (restrictedSources.isNotEmpty) {
        // Pre-request permission (first time popping system selection): Exact authorization according to the "Backname Directory" of each restricted source.
        // The old "data/obb" logic doesn't work -- Android 11+ put the authorization on.
        // The particle size is limited to a specific package directory (the root level cannot be authorized), and a tree covers only its own package directory.
        for (final src in restrictedSources) {
          await SafAndroidDataService.ensureTreeForPath(src);
        }
        final tmpBase = await Directory.systemTemp.createTemp('z3nf113_saf_src_');
        final downloaded = <String>[];
        for (final src in paths) {
          if (_isRestrictedAndroidPath(src)) {
            final isObb = src.contains('/Android/obb/');
            final dest = p.join(tmpBase.path, p.basename(src));
            if (await SafAndroidDataService.downloadPathViaSaf(src, dest, isObb: isObb)) {
              downloaded.add(dest);
            }
          } else {
            downloaded.add(src);
          }
        }
        effectivePaths = downloaded;
        if (effectivePaths.isEmpty) {
          if (context != null && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(L10n.of(context).restricted_dir_unauthorized)),
            );
          }
          selectedPaths.clear();
          notifyListeners();
          return;
        }
      }
    }

    if (format == 'tar.lz4' || format == 'tar.zst') {
      final totalSize = await _calculateTotalSize(paths);
      if (totalSize > 600 * 1024 * 1024) {
        if (context != null && context.mounted) {
          await FileActionDialogs.showWarningDialog(
            context,
            title: L10n.of(context).msg3df5ef6c,
            content: L10n.of(context).tar_zstd_size_warning,
          );
        }
        selectedPaths.clear();
        notifyListeners();
        return;
      }
    }

    selectedPaths.clear();
    notifyListeners();

    // Restricted directory (pure Shizuku no root): shell(uid 2000) with FUSE no other application
    // Android/{data, obb} Write permissions to write the archive directly to currentPath.
    // Change to local temporary file first compressed and uploaded by SAF to target directory after BackgroundArchiveService is completed
    // (Face-by-file, service-to-line write, only one-package scenario is handled here, file-by file back to the same logic).
    if (isRestrictedPath(currentPath) && !useRootMode && !separateArchives) {
      // The archive of the restricted directory is written back to the target directory by SAF, while SAF can only be authorized according to the particle size of the "Backname Directory"
      // (Android 11+ Prohibits award of Android/data root). The target tree can be identified before startup:
      // Otherwise, there's gonna be a progress bar running out and no compressor in the target list -- repeated feedback from past rounds.
      // That's why you can't get a compressed bag.
      final treeReady = await SafAndroidDataService.ensureTreeForPath(currentPath);
      if (!treeReady) {
        final reason = RootShizukuService.isAndroidDataObbRoot(currentPath)
            ? 'Writing to the Android/data and Android/obb root is not supported. Open a specific app folder'
            : 'Write access to this folder has not been granted';
        if (context != null && context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('${L10n.of(context).msg5fa802be}: $reason'),
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 4),
            ),
          );
        }
        selectedPaths.clear();
        notifyListeners();
        return;
      }
      final tempDir = Directory.systemTemp;
      final tempFileName = '$archiveName.$format';
      final tempPath = p.join(tempDir.path, tempFileName);
      if (context != null && context.mounted) {
        await BackgroundArchiveService.instance.startCompression(
          context: context,
          sourcePaths: effectivePaths,
          destinationPath: p.join(currentPath, tempFileName),
          format: format,
          level: compressionLevel,
          deleteSource: deleteSource,
          password: password,
          splitSizeMB: splitSizeMB,
          separateArchives: separateArchives,
          targetRefreshDir: currentPath,
          writeDestinationPath: tempPath,
          safLocalPath: tempPath,
          safParentDir: currentPath,
          safFileName: tempFileName,
          safIsObb: currentPath.contains('/Android/obb/'),
          provider: this,
        );
      } else {
        try {
          await ArchiveService.createArchive(
            sourcePaths: effectivePaths,
            destinationDir: tempDir.path,
            archiveName: archiveName,
            format: format,
            compressionLevel: compressionLevel,
            password: password,
            splitSizeMB: splitSizeMB,
            deleteSource: deleteSource,
            separateArchives: separateArchives,
          );
          final ok = await SafAndroidDataService.uploadFileViaSaf(
            tempPath,
            currentPath,
            tempFileName,
            isObb: currentPath.contains('/Android/obb/'),
          );
          if (ok) {
            try {
              await File(tempPath).delete();
            } catch (_) {}
          }
        } catch (e) {
          debugPrint('Error creating restricted archive: $e');
        }
        await loadDirectory(currentPath, showLoading: false, clearCache: true);
      }
      return;
    }

    if (context != null && context.mounted) {
      var destinationPath = p.join(currentPath, '$archiveName.$format');
      // If the target path already exists, automatically rename it (fast.zip-> Quickie (1).zipp-> Shortcut (2).zips)
      int counter = 1;
      while (File(destinationPath).existsSync()) {
        destinationPath = p.join(currentPath, '$archiveName($counter).$format');
        counter++;
      }
      // Saves the current path for refreshing after completion and avoids relying on potentially invalid context
      final targetDir = currentPath;
      await BackgroundArchiveService.instance.startCompression(
        context: context,
        sourcePaths: effectivePaths,
        destinationPath: destinationPath,
        format: format,
        level: compressionLevel,
        deleteSource: deleteSource,
        password: password,
        splitSizeMB: splitSizeMB,
        separateArchives: separateArchives,
        targetRefreshDir: targetDir,
        onComplete: () {
          loadDirectory(targetDir, showLoading: false, clearCache: true);
        },
        provider: this,
      );
      // startCompression returns immediately after starting Isolate (not awaiting completion of compression).
      // The compression progress is shown by BackgroundOperationProgressDialog.
      // Do not set activeTab.isLoading = true, otherwise you will always show the slide mask during the compression period.
      // Overlaying behind the progress window creates a "cuff" perception; directory refreshing is done by _onOperation Complete.
    } else {
      try {
        await ArchiveService.createArchive(
          sourcePaths: effectivePaths,
          destinationDir: currentPath,
          archiveName: archiveName,
          format: format,
          compressionLevel: compressionLevel,
          password: password,
          splitSizeMB: splitSizeMB,
          deleteSource: deleteSource,
          separateArchives: separateArchives,
        );
      } catch (e) {
        debugPrint('Error creating archive: $e');
      }

      selectedPaths.clear();
      await loadDirectory(currentPath, showLoading: false, clearCache: true);
    }
  }

  Future<int> _calculateTotalSize(List<String> paths) async {
    int total = 0;
    for (final path in paths) {
      try {
        final type = FileSystemEntity.typeSync(path);
        if (type == FileSystemEntityType.file) {
          total += File(path).lengthSync();
        } else if (type == FileSystemEntityType.directory) {
          final dir = Directory(path);
          await for (final entity in dir.list(recursive: true, followLinks: false)) {
            if (entity is File) {
              total += entity.lengthSync();
            }
          }
        }
      } catch (e) {
        debugPrint('Error calculating size for $path: $e');
      }
    }
    return total;
  }

  Future<void> extractArchiveDirectly(BuildContext context, String path) async {
    // V1 Crop: Zip:// Virtual Path (Incompressive Package Entry) cannot directly depress -- the entry is not real
    // File. "Dress to Current Position" please go extractZipEntriesToParent (browsing page connected).
    if (path.startsWith('zip://')) return;
    // Default release to archive position (ExtractArchiveDialog automatically retrieves dirdname based on archivePath, and then drops the compressor folder here)
    final archiveDir = p.dirname(path);
    // Pre-check: whether ZIP is encrypted. The encrypt package must start decompressing when it has the password -- otherwise the arcive package will
    // "Unforgettable" unwinds a bunch of 0 bytes, which users mistakenly assumed was archive damage (real machine feedback).
    var needsPassword = await ArchiveService.zipNeedsPasswordAsync(path);
    String? password;
    var passwordRejected = false;
    while (context.mounted) {
      final res = await ExtractArchiveDialog.show(
        context,
        archiveName: p.basename(path),
        archiveDir: archiveDir,
        archivePath: path,
        passwordRequired: needsPassword,
        initialPassword: password,
        passwordRejected: passwordRejected,
      );
      if (res == null || !context.mounted) return;
      password = res.password;
      if (needsPassword && (password == null || password.isEmpty)) {
        // The dialogue box does not start without a password (the dialogue box itself will use the red hint "that archive is encrypted").
        // Ask this one more time and avoid empty passwords to decode the 0 bytes file.
        passwordRejected = false;
        continue;
      }
      final result = await BackgroundArchiveService.instance.startExtraction(
        context: context,
        archivePath: path,
        destinationDir: res.destinationDir,
        password: password,
        provider: this,
      );
      if (result == ArchiveOpResult.passwordRequired ||
          result == ArchiveOpResult.passwordInvalid) {
        // Password problem: replay the "Input password" (the dialogue box will show red" password error, please re-enter),
        // Instead of throwing a "decompressive failure" to make users think the archive is broken.
        needsPassword = true;
        passwordRejected = result == ArchiveOpResult.passwordInvalid;
        password = null;
        if (!context.mounted) return;
        continue;
      }
      return;
    }
  }

  bool hasNativeViewer(String path) {
    // IM Additional Suffix (`app.apk.1`) will allow the MIME sniffing and extension to be judged to be all wrong - > in a homogenized path.
    final typePath = FileUtils.stripImAppendedSuffix(path);
    final mimeType = lookupMimeType(typePath) ?? '';
    final ext = FileUtils.effectiveExtensionWithDot(typePath);
    const docExts = ['.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx', '.epub', '.odt'];
    
    if (FileUtils.isArchive(path)) return true;
    if (mimeType.startsWith('image/')) return true;
    if (mimeType.startsWith('video/')) return true;
    if (mimeType.startsWith('audio/')) return true;
    if (FileUtils.isTextOrCode(path)) return true;
    if (const ['.db', '.sqlite', '.sqlite3', '.db3'].contains(ext)) return true;
    if (docExts.contains(ext)) return true;
    if (ApkInstallerService.isApk(path)) return true;
    // Fallback: any other file can be viewed as text/code in our built-in editor
    return true;
  }

  Future<void> openFileNatively(
    BuildContext context,
    String path, {
    bool showTypePickerForUnknown = false,
    List<String>? siblingPaths,
    List<String>? siblingNames,
  }) async {
    final opened = await _tryOpenBuiltInDirectly(
      context,
      path,
      siblingPaths: siblingPaths,
      siblingNames: siblingNames,
    );
    if (opened) return;

    if (showTypePickerForUnknown) {
      await _pickAndOpenBuiltInType(
        context,
        path,
        saveDefault: false,
        siblingPaths: siblingPaths,
        siblingNames: siblingNames,
      );
      return;
    }

    // Unknown format: Play unified "open with" windows (ES Styles: This applies default tick + list of external applications
    // + Always/ Only once) by showOpenWithSheet
    await showOpenWithSheet(
      context,
      path,
      siblingPaths: siblingPaths,
      siblingNames: siblingNames,
    );
  }

  /// Try to open it directly with a built-in viewer/ player by the actual file type.
  /// Returns whether to open successfully (true = processed; false = unknown format, need to allow the user to select type).
  Future<bool> _tryOpenBuiltInDirectly(
    BuildContext context,
    String path, {
    List<String>? siblingPaths,
    List<String>? siblingNames,
  }) async {
    // Saves the original path (for playlist index search) and then decrypts/streams encrypted files
    final originalPath = path;
    path = await _decryptCryptFileIfNeeded(path);

    // MIME (possibly unencrypted after OpenList, etc.) should be judged using deciphered real paths for encrypted files.
    // Decrypt the path back to the original one.
    // If none of the three can be convicted, then decrypt it.
    // The real file name is in the pocket, avoids falling into "unknown format" and makes it impossible to play.
    final realName = await _realNameOfEncryptedFile(originalPath);
    // IM Additional Suffix (`app.apk.1`) will deceive MIME Sniffing and Extended Name, uniform to the unicoded path:
    // Real reading and writing is still based on the original path, but only "what kind of judgment" goes down to a homogenized name.
    final mimeType = lookupMimeType(FileUtils.stripImAppendedSuffix(path)) ??
        lookupMimeType(FileUtils.stripImAppendedSuffix(originalPath)) ??
        (realName != null
            ? lookupMimeType(FileUtils.stripImAppendedSuffix(realName))
            : null) ??
        '';
    final ext = FileUtils.effectiveExtensionWithDot(realName ?? path);
    const docExts = ['.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx', '.epub', '.odt'];

    // "Shall remote position file be given to player": only the remote path under ** Remote tab** requires a cache disk such as a player.
    // - Can't look at `activeTab.isRemote` alone: 'Recent 'page / Category Page / Collection Folder / while the user is parked in a remote tab
    // ** Local absolute path**; error mark isRemote allows the player to enter.
    // "Awaiting completion of downloading" (video_player_screen.dart:428 /audio_player_screen.dart:389)
    // And that download never happens.
    // "Video and audio are both caches/loading errors".
    final isRemotePlaceholder = activeTab.isRemote &&
        !_isPathOnLocalStorage(path) &&
        !File(path).existsSync();

    if (FileUtils.isArchive(path)) {
      if (!context.mounted) return true;
      // `zip://{zipAbsolutePath}|{internalDir}` entering, browsing like a regular subdirectories.
      // History by pushPathToHistory naturally push--
      // From the zip view press back/hand gesture, the last one is the real directory where the zep is.
      await loadDirectory(FileUtils.buildZipVirtualPath(path, ''));
      return true;
    }

    // "Content is text, MIME is like audio video" format (. m3u/ . srt/ lrc...) must be below
    // / video / audio MIME ** before: `.m3u`
    // `audio/x-mpegurl`, if you don't stop it, you fall into an audio player.
    // And because this method has returned to true, it will no longer play the type selection.
    // .txt（GitHub issue #43）。
    // Encrypted files are re-judged by decrypting their true names: the current URL suffix is untrustworthy.
    if (FileUtils.isTextDespiteMediaMime(path) ||
        (realName != null && FileUtils.isTextDespiteMediaMime(realName))) {
      if (!context.mounted) return true;
      Navigator.push(context, MaterialPageRoute(builder: (_) => TextEditorScreen(filePath: path)));
      return true;
    }

    if (mimeType.startsWith('image/')) {
      if (!context.mounted) return true;
      // Path may have been a flow decrypt URL (encrypted image) directly to the viewer for rendering
      final isStream = path.startsWith('http://127.0.0.1');
      // When the page opens the image, hand "with the list of images in the directory" to the viewer.
      // - Encrypted directory also has to be sent: the list is collected by ** Original Path**, where encrypted entries are exchanged one by one
      // Fluid Decrypting URL (or the viewer failed to decode the cryptographic path and degraded to "1 of 1" cannot slide).
      final siblingImages =
          (siblingPaths != null && siblingPaths.isNotEmpty)
              ? CryptImageSiblings(
                  _withCurrentReplaced(siblingPaths, originalPath, path),
                  siblingNames ?? const [],
                )
              : _siblingImagePathsInCurrentTab(
                  originalPath,
                  currentDisplayPath: path,
                );
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => ImageViewerScreen(
            imagePath: path,
            streamUrl: isStream ? path : null,
            siblingPaths: siblingImages?.paths,
            siblingNames: siblingImages?.names,
          ),
        ),
      );
      return true;
    }

    if (mimeType.startsWith('video/')) {
      if (!context.mounted) return true;
      final folderVideoItems = activeTab.currentFiles
          .where((f) => !f.isDirectory && (lookupMimeType(f.displayPath)?.startsWith('video/') == true || FileUtils.isVideo(f.displayPath)))
          .toList();
      final folderVideoFiles = folderVideoItems.map((f) => f.path).toList();
      // Decrypt Encrypted Files in Playlist
      final decryptedVideoFiles = <String>[];
      for (final vp in folderVideoFiles) {
        decryptedVideoFiles.add(await _decryptCryptFileIfNeeded(vp));
      }
      int initialIndex = folderVideoFiles.indexOf(originalPath);
      if (initialIndex == -1) initialIndex = 0;

      // Playlist displays real filenames (f.name decrypted by CryptDirectoryLister)
      // Disaggregated basename (the latter will be shown as decrypt.mp4?path=...) without a code name or smoothness URL.
      final hasPlaylist = decryptedVideoFiles.isNotEmpty;
      final videoTitles = hasPlaylist
          ? folderVideoItems.map((f) => f.name).toList()
          : <String>[realName ?? p.basename(originalPath)];

      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => VideoPlayerScreen(
            videoPath: path,
            playlist: hasPlaylist ? decryptedVideoFiles : [path],
            playlistTitles: videoTitles,
            initialIndex: initialIndex,
            isRemote: isRemotePlaceholder,
          ),
        ),
      );
      return true;
    }

    if (mimeType.startsWith('audio/')) {
      if (!context.mounted) return true;
      final folderAudioFiles = activeTab.currentFiles
          .where((f) =>
              !f.isDirectory &&
              (lookupMimeType(FileUtils.stripImAppendedSuffix(f.path))
                      ?.startsWith('audio/') ==
                  true ||
                  FileUtils.isAudio(f.path)))
          .toList();

      // Decrypt Encrypted Files in Playlist
      final decryptedAudioPaths = <String>[];
      for (final f in folderAudioFiles) {
        decryptedAudioPaths.add(await _decryptCryptFileIfNeeded(f.path));
      }

      List<SongModel>? allSongs;
      int initialIndex = 0;

      // - must be matched with originalPath: at this point the path is already a decrypted temporary file/flux URL,
      // It's never the same as the (virtual/physical) path in the list, so allSongs has been null.
      // The player can only scan its own directory - > playlist displays a ciphertext file name and fails to play.
      if (folderAudioFiles.isNotEmpty && folderAudioFiles.any((f) => f.path == originalPath)) {
        allSongs = [];
        for (int i = 0; i < folderAudioFiles.length; i++) {
          final file = folderAudioFiles[i];
          // Show Real File Name (file.name decrypted by CryptDirectoryLister) instead of ciphertext Message
          final displayName = file.name;
          final songMap = {
            '_id': i,
            '_data': decryptedAudioPaths[i],
            'title': p.basenameWithoutExtension(displayName),
            'artist': L10n.of(context).msg5e32276d,
            'album': L10n.of(context).msg497ec49d,
            'duration': 0,
            'size': file.size,
            'display_name': displayName,
            'display_name_wo_ext': p.basenameWithoutExtension(displayName),
            'is_music': true,
          };
          allSongs.add(SongModel(songMap));
          if (file.path == originalPath) {
            initialIndex = i;
          }
        }
      }

      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => AudioPlayerScreen(
            audioPath: path,
            // The title is also decrypted with the real file name (path, possibly a temporary file name with a time stamp)
            title: realName ?? p.basename(originalPath),
            allSongs: allSongs,
            initialIndex: initialIndex,
            isRemote: isRemotePlaceholder,
          ),
        ),
      );
      return true;
    }

    if (FileUtils.isTextOrCode(path)) {
      if (!context.mounted) return true;
      Navigator.push(context, MaterialPageRoute(builder: (_) => TextEditorScreen(filePath: path)));
      return true;
    }

    if (const ['.db', '.sqlite', '.sqlite3', '.db3'].contains(ext)) {
      if (!context.mounted) return true;
      Navigator.push(context, MaterialPageRoute(builder: (_) => DatabaseReaderScreen(filePath: path)));
      return true;
    }

    if (docExts.contains(ext)) {
      if (!context.mounted) return true;
      Navigator.push(context, MaterialPageRoute(builder: (_) => DocumentViewerScreen(filePath: path)));
      return true;
    }

    if (ApkInstallerService.isApk(path)) {
      if (!context.mounted) return true;
      if (PreferencesService.getApkOpenMode() == 'chooser') {
        // System Selector Mode: Allow third-party installers such as InstallerX/InstallWithOptions to take over
        await openWithSystemChooser(path, mimeType: 'application/vnd.android.package-archive');
      } else {
        await ApkInstallerService.installApk(context, path);
      }
      return true;
    }

    return false;
  }

  /// Popup File Type Selector, open to the user-selected type of text/audio/ video/ image.
  /// [saveDefault] saves a specific type as the default action when it is true.
  Future<void> _pickAndOpenBuiltInType(
    BuildContext context,
    String path, {
    bool saveDefault = false,
    List<String>? siblingPaths,
    List<String>? siblingNames,
  }) async {
    final ext = FileUtils.effectiveExtensionWithDot(path);

    final builtInType = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => PickFileTypeSheet(
        fileName: p.basename(path),
        fileExtension: ext,
      ),
    );

    if (builtInType == null || !context.mounted) return;

    if (saveDefault) {
      await PreferencesService.saveDefaultOpenAction(ext, builtInType);
    }

    await _openBuiltInByType(
      context,
      path,
      builtInType,
      siblingPaths: siblingPaths,
      siblingNames: siblingNames,
    );
  }

  /// Open (and editable) any file with built-in text editor.
  ///
  /// "Open With -> the app Opens" for `.m3u`/`.srt` of this kind "MIME like audio video, content
  /// The text will be taken over directly by the [_tryOpenBuiltInDirectly] (advertised to audio).
  /// User does not have the opportunity to specify "I just want to edit text"; this entry displays this option and bypasses it
  /// Saved default opening preferences (GitHub issue#43).
  Future<void> openFileWithTextEditor(
    BuildContext context,
    String path,
  ) async {
    final target = await _decryptCryptFileIfNeeded(path);
    if (!context.mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => TextEditorScreen(filePath: target)),
    );
  }

  /// popup uniform "open with" selection window (ES file manager style, see [OpenWithAppDialog]),
  /// returns user selection; closing window returns round.
  Future<OpenWithAppChoice?> showOpenWithAppChoiceDialog(
    BuildContext context,
    String path, {
    String? mimeType,
  }) {
    return showDialog<OpenWithAppChoice>(
      context: context,
      builder: (_) => OpenWithAppDialog(
        // Future: Rebuilding in windows does not repeat queries
        appsFuture: getExternalOpenWithApps(path, mimeType: mimeType),
      ),
    );
  }

  /// Unlock "open" window entrance and execute selection results.
  /// "Open..." entry for three-point menus / long press menu / category pages, and openFile in
  /// Every time the "jump open mode dialogue box" closes and there is no saved default to open a pre-bullet window.
  ///
  /// [siblingPaths] / [siblingNames]: The same directory list is transected without it
  /// 1 of 1 can't slide right or left, as openFileNatively has agreed.
  Future<void> showOpenWithSheet(
    BuildContext context,
    String path, {
    List<String>? siblingPaths,
    List<String>? siblingNames,
  }) async {
    final ext = FileUtils.effectiveExtensionWithDot(path);

    final choice = await showOpenWithAppChoiceDialog(context, path);
    if (choice == null || !context.mounted) return;

    if (choice.isNative) {
      if (choice.always) {
        await PreferencesService.saveDefaultOpenAction(ext, 'native');
      }
      final opened = await _tryOpenBuiltInDirectly(
        context,
        path,
        siblingPaths: siblingPaths,
        siblingNames: siblingNames,
      );
      if (!opened && context.mounted) {
        await _pickAndOpenBuiltInType(
          context,
          path,
          saveDefault: false,
          siblingPaths: siblingPaths,
          siblingNames: siblingNames,
        );
      }
      return;
    }

    // External application: remember (always) to reach by package, otherwise only once
    final pkg = choice.app!.packageName;
    if (choice.always) {
      await PreferencesService.saveDefaultOpenAction(ext, 'external:$pkg');
    }
    await openWithSystemChooser(path, packageName: pkg);
  }

  /// Media directory pages straight to the "open mode" limiter before the viewer/player.
  ///
  /// Video/ Photo/ Audio Tile (to keep album slides and browsing, etc.)
  ///No change to openFile, but these categories as required** also play "open mode" when there is no default:
  /// * This extension is saved by default - > Opens directly to status (return true, caller continues push viewer)
  /// *Stand over opening dialogue box in settings - > Ibid.
  /// * No default and no skipping - > Unlock "open" window:
  /// - the app (+ Always Save Default)-> returns true to continue built-in open
  /// - External Application (+Always `external:<packageName>`)->As packaged and returned false
  /// * User cancels the window - > returns false, does nothing
  ///
  //A remote medium that only supports the local path (remote:// / http) cannot be handed over to an external application.
  /// Directly returns true to keep the built-in open act)
  Future<bool> ensureOpenWithChoice(BuildContext context, String path) async {
    if (path.startsWith('remote://') ||
        path.startsWith('cryptremote://') ||
        path.startsWith('http')) {
      return true;
    }
    final ext = FileUtils.effectiveExtensionWithDot(path);
    final saved = PreferencesService.getDefaultOpenAction(ext);
    if (saved != null) {
      // External application is remembered: encryption page straight to respect external default (consistent with openFile behaviour)
      if (saved.startsWith('external:')) {
        await openWithSystemChooser(
          path,
          packageName: saved.substring('external:'.length),
        );
        return false;
      }
      if (saved == 'external') {
        await openWithSystemChooser(path);
        return false;
      }
      return true; // 'native 'or specific built-in type: continue built-up open
    }
    if (_skipOpenWithDialog) return true;

    final choice = await showOpenWithAppChoiceDialog(context, path);
    if (choice == null || !context.mounted) return false;
    if (choice.isNative) {
      if (choice.always) {
        await PreferencesService.saveDefaultOpenAction(ext, 'native');
      }
      return true;
    }
    final pkg = choice.app!.packageName;
    if (choice.always) {
      await PreferencesService.saveDefaultOpenAction(ext, 'external:$pkg');
    }
    await openWithSystemChooser(path, packageName: pkg);
    return false;
  }

  /// Open files by specified built-in type (text/audio/video/image) to apply internal viewer/player
  Future<void> _openBuiltInByType(
    BuildContext context,
    String path,
    String type, {
    /// Caller 's known list of images in the same directory (encrypted directory / safe sandbox / remote encrypted directory).
    /// `_siblingImagePathsInCurrentTab` only recognizes `activeTab.currentFiles`,
    /// The encrypted page viewer entry is not in the list of browsing tabs at all.
    List<String>? siblingPaths,
    List<String>? siblingNames,
  }) async {
    // "Shall remote position file be given to player": only the remote path under ** Remote tab** requires a cache disk such as a player.
    // - Can't look at `activeTab.isRemote` alone: 'Recent 'page / Category Page / Collection Folder / while the user is parked in a remote tab
    // ** Local absolute path**; error mark isRemote allows the player to enter.
    // "Awaiting completion of downloading" (video_player_screen.dart:428 /audio_player_screen.dart:389)
    // And that download never happens.
    // "Video and audio are both caches/loading errors".
    final isRemotePlaceholder = activeTab.isRemote &&
        !_isPathOnLocalStorage(path) &&
        !File(path).existsSync();
    switch (type) {
      case 'text':
        Navigator.push(context, MaterialPageRoute(builder: (_) => TextEditorScreen(filePath: path)));
        break;
      case 'image':
        final decPath = await _decryptCryptFileIfNeeded(path);
        final isStream = decPath.startsWith('http://127.0.0.1');
        // Same as _tryOpenBuiltIndirectly: the list is collected by the original path**, encrypted entry(s)
        // displayPathResolver decrypts from the viewer.
        // Caller (encrypted directory browsing page) gives priority to the list when it is given: this type of entry is not available
        // `activeTab.currentFiles`, self-collecting must get nullium degraded into singles.
        // Can't slide right and left.
        final provided = siblingPaths != null && siblingPaths.isNotEmpty;
        final siblingImages = provided
            ? CryptImageSiblings(
                _withCurrentReplaced(siblingPaths, path, decPath),
                siblingNames ?? const [],
              )
            : _siblingImagePathsInCurrentTab(
                path,
                currentDisplayPath: decPath,
              );
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => ImageViewerScreen(
              imagePath: decPath,
              streamUrl: isStream ? decPath : null,
              siblingPaths: siblingImages?.paths,
              siblingNames: siblingImages?.names,
            ),
          ),
        );
        break;
      case 'video':
        // Remote tab and file is not cached locally: start stream play
        if (activeTab.isRemote && activeTab.remoteClient != null && !File(path).existsSync()) {
          final streamUrl = await _setupRemoteMediaStream(path);
          if (streamUrl != null && context.mounted) {
            final conn = activeTab.remoteConnection;
            if (conn != null) {
              // Videos of the same directory as playlist (heavy to a single file when a column fails)
              await _openRemoteMediaWithPlaylist(
                context,
                streamUrl: streamUrl,
                connectionId: conn.id,
                remotePath: path,
                listClient: activeTab.remoteClient!,
                isVideo: true,
              );
            } else {
              Navigator.push(context, MaterialPageRoute(
                builder: (_) => VideoPlayerScreen(videoPath: streamUrl, isRemote: true)));
            }
            break;
          }
          // Fluid failed, retreat: play after downloading to local cache
          if (context.mounted) {
            final localPath = await _downloadRemoteFileToCache(path);
            if (localPath != null) {
              Navigator.push(context, MaterialPageRoute(builder: (_) => VideoPlayerScreen(
                videoPath: localPath, playlist: [localPath], initialIndex: 0, isRemote: true,
              )));
              break;
            }
          }
        }
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => VideoPlayerScreen(
              videoPath: path,
              playlist: [path],
              initialIndex: 0,
              isRemote: isRemotePlaceholder,
            ),
          ),
        );
        break;
      case 'audio':
        // Remote tab and file is not cached locally: start stream play
        if (activeTab.isRemote && activeTab.remoteClient != null && !File(path).existsSync()) {
          final streamUrl = await _setupRemoteMediaStream(path);
          if (streamUrl != null && context.mounted) {
            final conn = activeTab.remoteConnection;
            if (conn != null) {
              // Same directory audio as play Queue (degradation to singles when a column fails)
              await _openRemoteMediaWithPlaylist(
                context,
                streamUrl: streamUrl,
                connectionId: conn.id,
                remotePath: path,
                listClient: activeTab.remoteClient!,
                isVideo: false,
              );
            } else {
              Navigator.push(context, MaterialPageRoute(builder: (_) => AudioPlayerScreen(
                audioPath: streamUrl, title: p.basenameWithoutExtension(path), isRemote: true,
              )));
            }
            break;
          }
          // Fluid failed, retreat: play after downloading to local cache
          if (context.mounted) {
            final localPath = await _downloadRemoteFileToCache(path);
            if (localPath != null) {
              Navigator.push(context, MaterialPageRoute(builder: (_) => AudioPlayerScreen(
                audioPath: localPath, title: p.basenameWithoutExtension(path), isRemote: true,
              )));
              break;
            }
          }
        }
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => AudioPlayerScreen(
              audioPath: path,
              title: p.basename(path),
              isRemote: isRemotePlaceholder,
            ),
          ),
        );
        break;
      default:
        // Underground: Open in Text
        Navigator.push(context, MaterialPageRoute(builder: (_) => TextEditorScreen(filePath: path)));
    }
  }

  /// Open file or URL by System Selector (Intent.createChooser)
  /// Support local file path and HTTP(S) URL (remote streaming)
  static const _platformChannel = MethodChannel('com.n1g31.z3nf113/root_shizuku');

  /// List media files of the same type as the current file in the remote directory and build playlists.
  ///
  /// returns `(playlist, titles, initialIndex)`, entry path is unified as
  /// `remote://{connId}|{remotePath}` (consistent with remote scanning of the category pages/custom),
  /// `VideoPlayerScreen._resolveRemotePath` when the player switches.
  /// returns null when unconstructed (caller down to single file play).
  ///
  /// Order of taking the list:
  /// 1. ** Prioritize [currentFiles]** on the current tab - but must first confirm that it does contain the current **
  /// This file** (which proves that it is the same directory) ... takes this video from a remote viewing point: list with
  /// The files in front of the user are identical and zero extra requests (FTP directory LIST is slow, one round trip)
  //It's gonna slow the player down.
  /// 2. Cache does not apply (user opens from external portals such as encryption page/defined remote scan)-> to do **real LIST**,
  /// Take the server's current content, not affected by an expired cache.
  ///
  /// Filter/sort/calculate to pure functions such as [selectRemoteMediaFiles].
  Future<(List<String>, List<String>, int)?> _buildRemoteMediaPlaylist({
    required RemoteClient client,
    required String connectionId,
    required String remotePath,
    required bool isVideo,
  }) async {
    var files = <RemoteMediaCandidate>[];

    // 1) Page Cache (used only if it proves that the cache is the directory where the current file is)
    final cached = selectRemoteMediaFiles(
      activeTab.currentFiles
          .map((f) => (path: f.path, name: f.name, isDirectory: f.isDirectory)),
      isVideo: isVideo,
    );
    if (cached.any((f) => f.path == remotePath)) {
      files = cached;
    }

    // 2) Cache not applicable: Real LIST
    if (files.isEmpty) {
      try {
        final parent = p.dirname(remotePath);
        final entries = await client.listDirectory(parent);
        files = selectRemoteMediaFiles(
          entries
              .map((e) => (path: e.path, name: e.name, isDirectory: e.isDirectory)),
          isVideo: isVideo,
        );
      } catch (e) {
        debugPrint('Failed to build remote playlist (directory listing error): $e');
      }
    }

    if (files.isEmpty) return null;
    return (
      buildRemotePlaylistPaths(connectionId, files),
      files.map((f) => f.name).toList(),
      remotePlaylistIndexOf(files, remotePath),
    );
  }

  /// Remote** Video/ Audio** Opens a single entry.
  ///
  /// Why harvest a function: the "open remote media" entry for this item is extremely numerous -- remote page views
  /// WebDAV Direct / Local Agent for two sub-branchs, `remote://` prefix (categorized page, custom remote scan)
  /// Two branches, `_openBuiltInByType`'s Video branch... have appeared several times in history.
  /// The rest of the entrances are as usual. Video and audio share the same set of "list-opening" processes, so you won't miss them again.
  ///
  /// - Video->[VideoPlayerScreen], playlist for same directory video;
  /// - Audio - > [AudioPlayerScreen], queued with ** Manually Constructed SongModel** for same directory audio
  /// (For rules see `buildRemoteAudioSongMaps`:`_data` also fills `remote://{connId}|{path}`,
  /// The player's existing `_resolveRemotePath` will be built on demand and the player side will not change)
  ///
  /// PL0PH Play address of the current file (WebDAV direct link HTTP URL or local agent URL);
  /// [remotePath] The true path of the current file on the server; [listClient] for column directories,
  /// The tab itself should be passed on to the connected clit.
  /// Reverse to a single file when building the list failed, without prejudice to "opening"
  Future<void> _openRemoteMediaWithPlaylist(
    BuildContext context, {
    required String streamUrl,
    required String connectionId,
    required String remotePath,
    required RemoteClient listClient,
    required bool isVideo,
    String? title,
  }) async {
    final pl = await _buildRemoteMediaPlaylist(
      client: listClient,
      connectionId: connectionId,
      remotePath: remotePath,
      isVideo: isVideo,
    );
    if (!context.mounted) return;

    if (isVideo) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => VideoPlayerScreen(
            videoPath: streamUrl,
            playlist: pl?.$1,
            playlistTitles: (pl == null || pl.$2.isEmpty) ? null : pl.$2,
            initialIndex: pl?.$3 ?? 0,
            isRemote: true,
          ),
        ),
      );
      return;
    }

    // Audio: Assemble the same directory as a SongModel queue (full-> player degraded to a single song when building failed)
    final songMaps = pl == null
        ? const <Map<String, dynamic>>[]
        : buildRemoteAudioSongMaps(pl.$1, pl.$2);
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => AudioPlayerScreen(
          audioPath: streamUrl,
          title: title ?? p.basenameWithoutExtension(remotePath),
          allSongs: songMaps.isEmpty
              ? null
              : songMaps.map((m) => SongModel(m)).toList(),
          initialIndex: pl?.$3 ?? 0,
          isRemote: true,
        ),
      ),
    );
  }

  /// Starts streaming for remote files, returns URL.
  /// WebDAV HTTP current (libmpv original Range request, fluid without Caden),
  /// FTP/SFTP takes the local proxy server (by downloading and pushing).
  /// returns null when failed and the caller returns to download mode.
  Future<String?> _setupRemoteMediaStream(String remotePath) async {
    try {
      final conn = activeTab.remoteConnection;
      if (conn == null) return null;

      // WebDAV Direct Streaming URL (libmpv original HTTP Range request, consistent with normal extension file)
      final directClient = createRemoteClient(conn);
      try {
        final streamUrl = await directClient.getStreamUrl(remotePath);
        if (streamUrl != null) {
          debugPrint('_setupRemoteMediaStream: using direct streaming URL');
          return streamUrl;
        }
      } finally {
        // getStreamUrl does not need connect, but created clit
        try { await directClient.disconnect(); } catch (_) {}
      }

      // Non-HTTP flow protocol (FTP/SFTP etc.): via local proxy server
      final fileItem = currentFiles.where((f) => f.path == remotePath).firstOrNull;
      final knownSize = (fileItem != null && fileItem.size > 0) ? fileItem.size : null;

      final downloadClient = createRemoteClient(conn);
      await downloadClient.connect();
      final seekClient = createRemoteClient(conn);
      await seekClient.connect();

      final proxyUrl = await RemoteStreamingService.instance.startStreaming(
        downloadClient, remotePath, p.basename(remotePath),
        fileSize: knownSize,
        seekClient: seekClient,
      );
      return proxyUrl;
    } catch (e) {
      debugPrint('_setupRemoteMediaStream failed: $e');
      return null;
    }
  }

  /// Download remote files to local cache, return to local path.
  /// Return null.
  Future<String?> _downloadRemoteFileToCache(String remotePath) async {
    try {
      final remoteClient = activeTab.remoteClient;
      if (remoteClient == null) return null;
      final cacheDir = Directory('/storage/emulated/0/Z3nF113');
      if (!cacheDir.existsSync()) cacheDir.createSync(recursive: true);
      final cachePath = p.join(cacheDir.path, p.basename(remotePath));
      if (!File(cachePath).existsSync()) {
        await remoteClient.downloadFile(remotePath, cachePath, (progress) {});
      }
      return cachePath;
    } catch (e) {
      debugPrint('_downloadRemoteFileToCache failed: $e');
      return null;
    }
  }

  /// Download remote files to local cache directory and return to local path.
  /// Unlike "existes skipping": delete half of the potentially residual/damaged files first, download and verify
  /// "File exists + non-empty + size is consistent with remote (if available)", deleting retry;
  /// Still fails to throw a clear anomaly -- never again turn bad files over to the system installer/compress package viewer (which could lead to an error of interpretation).
  /// [client] connected remote client; [remotePath] remote path; [fileName] cache filename.
  /// Download remote files to local cache and verify integrity (for open/ install remote files).
  ///
  /// Eject a cancelable download progress window when entering [progressContext] (filename + percentage)
  /// / Downloaded byte + Cancel button. Open remote .apk (100~200 MB, especially mobile network) before
  /// / VPN) No hint at all, and users will misunderstand that the click is not effective (Issue #83 feedback).
  /// Small files flash through windows at an acceptable cost; delete half of the cache after cancellation and throw Cancelled.
  Future<String> _downloadRemoteFileVerified(
    RemoteClient client,
    String remotePath,
    String fileName, {
    BuildContext? progressContext,
  }) async {
    final cacheDir = Directory('/storage/emulated/0/Z3nF113');
    if (!cacheDir.existsSync()) cacheDir.createSync(recursive: true);
    final cachePath = p.join(cacheDir.path, fileName);

    if (File(cachePath).existsSync()) {
      try {
        await File(cachePath).delete();
      } catch (_) {}
    }

    int? remoteSize;
    try {
      remoteSize = await client.getFileSize(remotePath).timeout(const Duration(seconds: 5));
    } catch (_) {
      remoteSize = null;
    }

    // --Progical window (can be cancelled) --
    ValueNotifier<double>? progressNotifier;
    ValueNotifier<int>? bytesNotifier;
    ProgressDialogHandle? dialogHandle;
    var downloadCancelled = false;
    if (progressContext != null && progressContext.mounted) {
      progressNotifier = ValueNotifier<double>(-1); // -1 = Total size unknown (undetermined)
      bytesNotifier = ValueNotifier<int>(0);
      dialogHandle = ProgressDialogHandle();
      showDialog(
        context: progressContext,
        barrierDismissible: false,
        builder: (dialogContext) {
          dialogHandle!.attach(dialogContext);
          final l10n = L10n.of(dialogContext);
          return PopScope(
            canPop: false,
            child: AlertDialog(
              title: Text(l10n.remote_download_progress),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                  const SizedBox(height: 16),
                  ValueListenableBuilder<double>(
                    valueListenable: progressNotifier!,
                    builder: (_, prog, __) => LinearProgressIndicator(
                      value: prog < 0 ? null : prog.clamp(0.0, 1.0),
                    ),
                  ),
                  const SizedBox(height: 8),
                  ValueListenableBuilder<int>(
                    valueListenable: bytesNotifier!,
                    builder: (_, bytes, __) => Text(
                      progressNotifier!.value >= 0
                          ? '${(progressNotifier!.value * 100).toStringAsFixed(1)}%  ·  '
                              '${FileUtils.formatBytes(bytes, 1)}'
                          : FileUtils.formatBytes(bytes, 1),
                      style: Theme.of(dialogContext).textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    downloadCancelled = true;
                    client.cancel();
                  },
                  child: Text(l10n.ui_cancel),
                ),
              ],
            ),
          );
        },
      );
    }

    void closeDialog() {
      // Close the window first, then dispose, avoid "dispose and still be bugged."
      dialogHandle?.close();
      dialogHandle = null;
      progressNotifier?.dispose();
      bytesNotifier?.dispose();
      progressNotifier = null;
      bytesNotifier = null;
    }

    try {
      for (int attempt = 0; attempt < 2; attempt++) {
        try {
          await client.downloadFile(remotePath, cachePath, (progress) {
            progressNotifier?.value = progress;
            if (remoteSize != null && remoteSize > 0) {
              bytesNotifier?.value = (progress * remoteSize).round();
            }
          });
        } catch (e) {
          debugPrint('Remote file download failed (attempt ${attempt + 1}): $e');
        }
        if (downloadCancelled) {
          // User cancels: clean half of the cache and abort (no retrying).
          try {
            await File(cachePath).delete();
          } catch (_) {}
          throw Exception('Cancelled');
        }
        final f = File(cachePath);
        if (await f.exists()) {
          final sz = await f.length();
          bytesNotifier?.value = sz;
          final ok = sz > 0 && (remoteSize == null || remoteSize <= 0 || sz == remoteSize);
          if (ok) return cachePath;
        }
        // Validation failed: retry after deleting
        try {
          await File(cachePath).delete();
        } catch (_) {}
      }

      final finalSize = File(cachePath).existsSync() ? await File(cachePath).length() : 0;
      throw Exception('Remote file download incomplete (local ${finalSize} bytes'
          '${remoteSize != null && remoteSize > 0 ? ' / remote $remoteSize bytes' : ''}), cannot open');
    } finally {
      closeDialog();
    }
  }

  /// [packageName]: Non-empty = opened directly with the "always" default application (application of internal autonomous memory),
  /// Not relying on a system parser -- Naked ACTION_VIEW will be taken over directly by default application preset by the system, video/
  /// Audio/photograph especially). Original side by package name; failed (if the application has been unmounted) automatically returns the system selection.
  Future<void> openWithSystemChooser(
    String path, {
    String? mimeType,
    String? packageName,
  }) async {
    // IM Additional Suffix (`app.apk.1`) also gives the correct system MIME, otherwise the System Selector cannot recognize it.
    final mime = mimeType ?? lookupMimeType(FileUtils.stripImAppendedSuffix(path)) ?? '*/*';
    // System Selector is the original UI and does not get "in-application language" (this language only works on the Flutter layer).
    // Titles must be passed here, otherwise it will never be hard-coded in Chinese. Can't get context full,
    // The system uses its own localized headlines.
    final chooserCtx = navigatorKey.currentContext;
    Future<void> invoke(String? pkg) =>
        _platformChannel.invokeMethod('openWithChooser', {
          'path': path,
          'mimeType': mime,
          if (pkg != null) 'packageName': pkg,
          if (chooserCtx != null) 'title': L10n.of(chooserCtx).open_with_title,
        });
    try {
      await invoke(packageName);
    } catch (e) {
      debugPrint('[openWithSystemChooser] $path (${packageName ?? 'chooser'}): $e');
      if (packageName != null) {
        // Remember applications are no longer available (unmount/disable, etc.): retreat system selection, do not allow files to open
        try {
          await invoke(null);
        } catch (_) {}
      }
    }
  }

  /// Query opens the list of external applications for [path] (third party before, system after application, label upgrade).
  /// for use in the application selection list "Always+External System Chooser".
  Future<List<ExternalOpenWithApp>> getExternalOpenWithApps(
    String path, {
    String? mimeType,
  }) async {
    try {
      final mime = mimeType ?? lookupMimeType(FileUtils.stripImAppendedSuffix(path)) ?? '*/*';
      final raw = await _platformChannel
          .invokeMethod<List<dynamic>>('getOpenWithApps', {'mimeType': mime, 'path': path});
      if (raw == null) return const <ExternalOpenWithApp>[];
      return raw
          .map((e) => ExternalOpenWithApp.fromMap(e))
          .whereType<ExternalOpenWithApp>()
          .toList();
    } catch (e) {
      debugPrint('[getExternalOpenWithApps] $e');
      return const <ExternalOpenWithApp>[];
    }
  }

  // ───────────────────────────────────────────────────────────────────
  // Encrypting Session limiter + Encryption Sensitivity File Operation (Issue 1: In situ Encryption Files can be renamed/ copied/moved/deleted,
  // - Automatic decryption between passwords; locking doors need to be unlocked by safe session before execution)
  // ───────────────────────────────────────────────────────────────────

  /// returns the [BuildContext] that can be used for popup windows (prefer to caller, otherwise use global navigatorKey).
  BuildContext? _gateContext(BuildContext? context) =>
      context ?? navigatorKey.currentContext;

  /// Whether the local path touches encrypted content requires a session unlocking the limiter (remote path ignore).
  Future<bool> _needsLocalCryptAccess(String path) async {
    if (path.startsWith('remote://') || path.startsWith('http')) return false;
    // The order is crucial: the "real and non-encrypted local file" has to be prejudged.
    // In situ encryption will register the parent directory (and even store root directories) in an "encrypted directory registration form."
    // _appendRecordedDirMounts thus constructed mount point containsPath hits under this directory
    // **All **Trails; if the mount point is checked first, any common and explicit file will be misconstrued as encrypted content ->
    // Open any file and play the safe unlock.
    // The virtual path of the encrypted files does not exist on disks, does not hit this short circuit and still walk through the lower limiter.
    if (await File(path).exists() && !await _isEncryptedPhysicalFile(path)) {
      return false;
    }
    await _ensureCryptMountsLoaded();
    if (_findCryptMountForBrowse(path) != null) return true;
    if (await _ephemeralMountForDir(p.dirname(path)) != null) return true;
    if (await _ancestorCryptMountFor(path) != null) return true;
    if (await _isEncryptedPhysicalFile(path)) return true;
    return false;
  }

  /// The pre-encryption session unlocks the limiter.
  ///
  /// returns `true` = unlocked to continue; `false` > user cancels. Conservative release when not available
  /// (theoretically a caller can always provide context or global navigatorKey availability).
  Future<bool> _ensureVaultSession(BuildContext? context) async {
    final ctx = _gateContext(context);
    if (ctx == null) return true;
    return requireVaultSessionUnlock(ctx);
  }

  /// parsing the encryption context of local paths.
  ///
  /// returns: `(mount point, real physical disk path, whether the entity is encrypted,
  /// whether it is a directory)`. A null mount point and isEncrypted == false mean plaintext.
  Future<
      ({
        CryptMountPoint? mount,
        String physical,
        bool isEncrypted,
        bool isDirectory,
      })> _analyzeCryptSource(String path) async {
    // Restricted Path (other applications Android/{data, obb}) Shortcut: App Process Dart IO Company
    // Stat will be rejected by FUSE (`PathAccessException: Exists failed`), each step below
    // Encryption determinations do not run -- while this function is on the path to delete/ rename ** outside of Try**,
    // And the encryption mount could only be built in a user-controlled directory.
    // It won't fall in the restricted area, and just press "expressly, without a mount point" to return.
    // .isDirectory uses restricted access and does not have access to file processing.
    if (_isRestrictedAndroidPath(path)) {
      return (
        mount: null,
        physical: path,
        isEncrypted: false,
        isDirectory: await typeViaRestrictedVariants(path) ==
            FileSystemEntityType.directory,
      );
    }
    await _ensureCryptMountsLoaded();
    CryptMountPoint? mount = _findCryptMountForBrowse(path);
    // Normal specified file (not in any encrypted mount point and not really encrypted): no encryption required.
    if (mount == null &&
        await File(path).exists() &&
        !await _isEncryptedPhysicalFile(path)) {
      final isDir = await FileSystemEntity.isDirectory(path);
      return (mount: null, physical: path, isEncrypted: false, isDirectory: isDir);
    }
    mount ??= await _ephemeralMountForDir(p.dirname(path));
    mount ??= await _ancestorCryptMountFor(path);
    String physical = path;
    if (mount != null) {
      physical = await mount.resolvePhysicalPath(path);
    } else if (await _isEncryptedPhysicalFile(path)) {
      mount = await _buildMasterMountFor(p.dirname(path));
      if (mount != null) physical = await mount.resolvePhysicalPath(path);
    }
    final isDir = await FileSystemEntity.isDirectory(physical);
    // Whether or not the contents of the directory can also only look at disk facts and cannot be judged by `physical != path`:
    // The original encrypted directory** will change the name of the directory to a confidential file** but the mount point root (container) will not be changed.
    // In both cases, `physical` may be equal to `path` and the old writing will put "from a folder that is still encrypted."
    // Copying subfolders out "by mistake, the user has access to encrypted files.
    //
    // - Source in [CryptOperations.dirNeedsCryptTransfer].
    // [CryptOperations.isDirectoryStillEncrypted] with target direction (see directory name only)
    // Yes ** two different semantic**: Decrypted transmissions are article-by-article, the express entry is copied and does not exist
    // The risk of "silent encryption of user files"; conversely, if the source is looking for a directory name only, it's from the folder.
    // The file's normal directory. A copy of the encrypted file will be dropped to a specified target and copied into an encrypted directory.
    // And then the whole directory encryption section will encrypt a second time that there's already a ciphertext message.
    final isEncrypted = mount != null &&
        (isDir
            ? await CryptOperations.dirNeedsCryptTransfer(physical, mount: mount)
            : await _isEncryptedPhysicalFile(physical));
    return (mount: mount, physical: physical, isEncrypted: isEncrypted, isDirectory: isDir);
  }

  /// parsing the encryption context of the destination directory ([folder] is a virtual directory path).
  ///
  /// - Return the mount point only if the destination directory** is currently an encrypted directory entity**, otherwise all return
  /// `(null, folder)` treated with stated objective:
  /// - parsed physical path! = Virtual path - The real name of the directory on disk is a ciphertext address
  /// (`resolvePhysicalPath` only gives different results when the ciphertext path does exist on disk.)
  /// Here again `exists` is used to review and avoid the use of passwords for non-existent paths when suffixing/coding is inconsistent;
  /// - Parsing results are its own time (mount point root / normal directory), given
  /// [CryptOperations.isDirectoryStillEncrypted] based on disk facts.
  ///
  /// We can't use a signal like "Teampoint root continues to encrypt" with a code in the directory:
  //The former will allow ** decrypted directories** to continue encrypting new files; the latter will leave only one message in the folder.
  ///File folder (user only encrypted one of the files in situ or copied a ciphertext from elsewhere)
  /// File) New duplicates/cutted files** silent encryption** (user feedback bug.
  ///
  /// Mount Point Search aligns to browse [loadDirectory] (continuing mount point - > there is a ciphertext in the directory - )
  /// hieroglyphic: Subpaths in encrypted directory are **virtual paths** that do not exist on disk.
  /// Without the ancestors, "Placing into an encrypted directory" would be a clear target and enter the non-existent path.
  /// The real directory is not for ancestry.
  Future<({CryptMountPoint? mount, String physicalDir})> _analyzeCryptDestDir(
    String folder,
  ) async {
    // Short circuit for restricted target directory (with _analyzeCryptSource): Dart IO stat will be rejected by FUSE
    // Throwing EACCES and _ephemeralMountForDir to sweep the contents of the directory will fail in the restricted area.
    // Encryption mounts do not fall in restricted areas.
    // The sidewalk's in charge.
    if (_isRestrictedAndroidPath(folder)) {
      return (mount: null, physicalDir: folder);
    }
    await _ensureCryptMountsLoaded();
    CryptMountPoint? mount = _findCryptMountForBrowse(folder);
    mount ??= await _ephemeralMountForDir(folder);
    if (mount == null && !await Directory(folder).exists()) {
      mount ??= await _ancestorCryptMountFor(folder);
    }
    if (mount == null) return (mount: null, physicalDir: folder);

    final resolved = await mount.resolvePhysicalPath(folder);
    final isSamePath = CryptMountService.normalizePosix(resolved) ==
        CryptMountService.normalizePosix(folder);
    if (!isSamePath) {
      // The real name on the disk is a crypto-- the directory entity itself is an encrypted directory.
      if (await Directory(resolved).exists()) {
        return (mount: mount, physicalDir: resolved);
      }
      // It's neither itself, nor the corresponding cryptographic path-- not an encrypted directory.
      return (mount: null, physicalDir: folder);
    }
    // It's on the disk itself: only a directory name is an encrypted directory in its own right.
    // "General Directory with Fragmented ciphertext" "mountpoint root container" doesn't count.
    if (await CryptOperations.isDirectoryStillEncrypted(folder, mount: mount)) {
      return (mount: mount, physicalDir: folder);
    }
    return (mount: null, physicalDir: folder);
  }

  /// Delete physical files/dirs on disk (encrypted scenario bypassing the wastebin, direct physical deletion).
  Future<void> _deletePhysical(String physical, {required bool isDir}) async {
    if (isDir) {
      await Directory(physical).delete(recursive: true);
    } else {
      await File(physical).delete();
    }
  }

  /// Copy/Move (Cnitted) Encryption Perceptive Single Entry.
  ///
  /// [isCut]=true is moved (delete source after completion); false is copied (reserved source).
  ///
  /// ** semantic protocol (user explicitly requested, not changed)**: copying/cutting is responsible only for "handling",** not changing
  /// Encryption status of the file** -- The password is everywhere, and there will be no automatic decryption.
  /// To get an express statement, only "decrypt." Four branches:
  /// - ciphertext - > Explicit Target: **Stand the original ** ciphertext (disk name + byte not moving; copy left, move deleted)
  /// - Express - > ciphertext Target: Encrypt to target with target directory configuration (repeal left text; move deleted message)
  /// - code-> password target: cross-configuration heavy encryption (decrypt to provisional and encrypt to target);
  /// This is ** the target itself is a necessary step to encrypt **.
  //The product is still encrypted. It's not automatically decrypted.
  /// - Both: Normal copying
  /// [onProgress] is the **byte level** progress callback (currently processed bytes, total bytes of current files),
  /// Displayed by caller (paste progress window); default does not affect any behavior.
  Future<void> _cryptAwareCopyOrMove({
    required String source,
    required String destFolder,
    required bool isCut,
    void Function(int bytes, int total)? onProgress,
  }) async {
    final src = await _analyzeCryptSource(source);
    final dst = await _analyzeCryptDestDir(destFolder);

    final plainName = p.basename(source); // Decrypt name or target name for UI display

    if (src.isDirectory) {
      await _cryptAwareTransferDir(
        src: src,
        dst: dst,
        plainName: plainName,
        isCut: isCut,
        onProgress: onProgress,
      );
    } else {
      await _cryptAwareTransferFile(
        src: src,
        dst: dst,
        plainName: plainName,
        isCut: isCut,
        onProgress: onProgress,
      );
    }

    // Encryption content has changed: empty ephemeral cache and refresh the relevant tab so that the browsing page is displayed instantaneously.
    await refreshCryptMountPoints();
    await _refreshTabForPath(destFolder);
    final srcDir = p.dirname(source);
    if (srcDir != destFolder) await _refreshTabForPath(srcDir);
    if (isCut) MediaProvider.instance?.pruneDeletedMediaPaths([source]);
  }

  /// Test injection point: Run only [_cryptAwareCopyOrMove]** Core removal logic** (mountpoint resolution +)
  //, ** Do not update the page and do not send a UI notification.
  ///
  /// Why it's needed: copying/cutting the core synonym (especially "where to go or where to") is worth using this machine.
  /// Integration test locked, while `copyItem`/`moveItem` tail will `loadDirectory` refresh tabs--
  /// Real FakeAsync files in `testWidgets` and refresher will hang on to each other.
  /// The real machine reappears. Take the pure logic out here and use normal `test()` to verify it.
  ///
  /// Production links without passing this method (`copyItem`/`moveItem`/ `_pasteCryptAware` each directly)
  /// `_cryptAwareCopyOrMove`.
  @visibleForTesting
  Future<void> debugCryptTransfer({
    required String source,
    required String destFolder,
    required bool isCut,
    void Function(int bytes, int total)? onProgress,
  }) async {
    final src = await _analyzeCryptSource(source);
    final dst = await _analyzeCryptDestDir(destFolder);
    final plainName = p.basename(source);
    if (src.isDirectory) {
      await _cryptAwareTransferDir(
        src: src,
        dst: dst,
        plainName: plainName,
        isCut: isCut,
        onProgress: onProgress,
      );
    } else {
      await _cryptAwareTransferFile(
        src: src,
        dst: dst,
        plainName: plainName,
        isCut: isCut,
        onProgress: onProgress,
      );
    }
  }

  Future<void> _cryptAwareTransferFile({
    required ({
      CryptMountPoint? mount,
      String physical,
      bool isEncrypted,
      bool isDirectory,
    }) src,
    required ({CryptMountPoint? mount, String physicalDir}) dst,
    required String plainName,
    required bool isCut,
    void Function(int bytes, int total)? onProgress,
  }) async {
    if (src.isEncrypted && dst.mount == null) {
      // ciphertext - > Explicit target: ** The original text is moved without automatic decryption**.
      //
      // Copying/cutting is only for removal and cannot change the encryption status of a file (user explicitly requested: encrypted files)
      // After copying to another directory, "it's still a encrypted file and it's not automatically decrypted."
      // ** ciphertext **, so that one of the targets is recognizable and used by crypt tools/the app
      // The legal ciphertext file, not the "specify name + encrypted content" fake file that opens a mess.
      //
      // Don't change "decrypt to target": it makes the "reproducing" and the "decrypted" in the menu fall apart.
      // Unable to copy and silently get the statement. Please go "decrypt."
      // `VaultCryptService.decryptInPlace`; Remote = `decryptRemoteInPlace`)
      // Remotely Same: Remote encryption files are copied locally as well as original port codes, see `_pasteFileToTab`.
      final diskName = p.basename(src.physical);
      await _plainCopyPhysical(src.physical, dst.physicalDir, diskName, isDir: false);
      if (isCut) await _deletePhysical(src.physical, isDir: false);
    } else if (!src.isEncrypted && dst.mount != null) {
      // Password: Encrypt to target with destination directory configuration
      final encName = dst.mount!.crypt.encryptFileName(plainName);
      final destEnc = p.join(dst.physicalDir, encName);
      await CryptOperations(dst.mount!).encryptFileTo(
        src.physical,
        destEnc,
        onFileProgress: onProgress,
      );
      if (isCut) await _deletePhysical(src.physical, isDir: false);
    } else if (src.isEncrypted && dst.mount != null) {
      // ciphertext - > ciphertext: Cross-configuration heavy encryption (decrypt to provisional and encrypt to target).
      // Two times the same data (decryption + encryption) and 200 per cent if reported in both cases;
      // Here are 0-50% of the current files that have been mapd twice to 50-100%, with a single view.
      void Function(int, int)? firstPass;
      void Function(int, int)? secondPass;
      if (onProgress != null) {
        final report = onProgress;
        firstPass = (bytes, total) => report(total > 0 ? bytes ~/ 2 : 0, total ~/ 2);
        secondPass = (bytes, total) =>
            report(total > 0 ? total ~/ 2 + bytes ~/ 2 : 0, total);
      }
      final tempDir = await _getCryptTempDir();
      final tmpPlain = p.join(tempDir, '${DateTime.now().millisecondsSinceEpoch}_$plainName');
      await CryptOperations(src.mount!).decryptFileTo(
        src.physical,
        tmpPlain,
        onFileProgress: firstPass,
      );
      final encName = dst.mount!.crypt.encryptFileName(plainName);
      final destEnc = p.join(dst.physicalDir, encName);
      await CryptOperations(dst.mount!).encryptFileTo(
        tmpPlain,
        destEnc,
        onFileProgress: secondPass,
      );
      try {
        await File(tmpPlain).delete();
      } catch (_) {}
      if (isCut) await _deletePhysical(src.physical, isDir: false);
    } else {
      // Both ends are specified (source is unencrypted ordinary file/ target in the mount point is also an explicit directory):
      // You can't just delete the source -- `_pasteCryptAware` will put the clipboard in.
      // Each entry is sent to this method (as long as one of them involves encryption), with only deletions = silent loss of file.
      await _plainCopyPhysical(src.physical, dst.physicalDir, plainName, isDir: false);
      if (isCut) await _deletePhysical(src.physical, isDir: false);
    }
  }

  /// Explicit - > Clear Pocket Copy (Retention Source) for both ends of the crypt transfer branch.
  Future<void> _plainCopyPhysical(
    String srcPath,
    String destDir,
    String name, {
    required bool isDir,
  }) async {
    final destPath = p.join(destDir, name);
    if (isDir) {
      final dest = Directory(destPath);
      if (!await dest.exists()) await dest.create(recursive: true);
      await _copyDirectory(Directory(srcPath), dest);
    } else {
      final parent = Directory(destDir);
      if (!await parent.exists()) await parent.create(recursive: true);
      await File(srcPath).copy(destPath);
    }
  }

  Future<void> _cryptAwareTransferDir({
    required ({
      CryptMountPoint? mount,
      String physical,
      bool isEncrypted,
      bool isDirectory,
    }) src,
    required ({CryptMountPoint? mount, String physicalDir}) dst,
    required String plainName,
    required bool isCut,
    void Function(int bytes, int total)? onProgress,
  }) async {
    if (src.isEncrypted && dst.mount == null) {
      // BCC - > Explicit target: whole tree** to carry the original message without automatically decrypting** (with branch of file).
      // The fallback folder on the disk is reserved for all levels of the password, and the target gets an equivalent password directory.
      final diskName = p.basename(src.physical);
      await _plainCopyPhysical(src.physical, dst.physicalDir, diskName, isDir: true);
      if (isCut) await _deletePhysical(src.physical, isDir: true);
    } else if (!src.isEncrypted && dst.mount != null) {
      await _encryptDirPlainToCrypt(
        srcPlainDir: src.physical,
        dstMount: dst.mount!,
        destParentDir: dst.physicalDir,
        cryptDirName: plainName,
        onProgress: onProgress,
      );
      if (isCut) await _deletePhysical(src.physical, isDir: true);
    } else if (src.isEncrypted && dst.mount != null) {
      // Cross-configuration reencryption: decrypt to temporary directory and encrypt into target
      final tempDir = await _getCryptTempDir();
      final tmpPlainDir = p.join(tempDir, '${DateTime.now().millisecondsSinceEpoch}_$plainName');
      await _decryptDirCryptToPlain(
        srcMount: src.mount!,
        srcPhysicalDir: src.physical,
        destParentDir: tempDir,
        plainDirName: p.basename(tmpPlainDir),
      );
      await _encryptDirPlainToCrypt(
        srcPlainDir: tmpPlainDir,
        dstMount: dst.mount!,
        destParentDir: dst.physicalDir,
        cryptDirName: plainName,
        onProgress: onProgress,
      );
      try {
        await Directory(tmpPlainDir).delete(recursive: true);
      } catch (_) {}
      if (isCut) await _deletePhysical(src.physical, isDir: true);
    } else {
      // Both ends are specified (source is unencrypted ordinary directory / target in mount point is also explicit):
      // Normal copying, also not just deleting the source (see [_plainCopyPhysical] comment).
      await _plainCopyPhysical(src.physical, dst.physicalDir, plainName, isDir: true);
      if (isCut) await _deletePhysical(src.physical, isDir: true);
    }
  }

  /// Reciprocal decrypts an encrypted directory to a specified directory (retention source).
  Future<void> _decryptDirCryptToPlain({
    required CryptMountPoint srcMount,
    required String srcPhysicalDir,
    required String destParentDir,
    required String plainDirName,
    void Function(int bytes, int total)? onProgress,
  }) async {
    final plainDir = Directory(p.join(destParentDir, plainDirName));
    if (!await plainDir.exists()) await plainDir.create(recursive: true);
    final lister = CryptDirectoryLister(srcMount);
    final entries = await lister.listDirectory(srcPhysicalDir, onlyEncrypted: false);
    for (final entry in entries) {
      final childPlain = p.join(plainDir.path, entry.name);
      if (entry.isDirectory) {
        await _decryptDirCryptToPlain(
          srcMount: srcMount,
          srcPhysicalDir: entry.physicalPath,
          destParentDir: plainDir.path,
          plainDirName: entry.name,
          onProgress: onProgress,
        );
      } else if (entry.isEncrypted) {
        await CryptOperations(srcMount).decryptFileTo(
          entry.physicalPath,
          childPlain,
          onFileProgress: onProgress,
        );
      } else {
        // Clear file mixed in source directory: copy directly
        await File(entry.physicalPath).copy(childPlain);
      }
    }
  }

  /// Recursive encryption of a specified directory to an encrypted directory (retention source).
  Future<void> _encryptDirPlainToCrypt({
    required String srcPlainDir,
    required CryptMountPoint dstMount,
    required String destParentDir,
    required String cryptDirName,
    void Function(int bytes, int total)? onProgress,
  }) async {
    final cryptDirNameEnc = dstMount.crypt.encryptDirName(cryptDirName);
    final cryptDir = Directory(p.join(destParentDir, cryptDirNameEnc));
    if (!await cryptDir.exists()) await cryptDir.create(recursive: true);
    final entities = await Directory(srcPlainDir).list().toList();
    for (final entity in entities) {
      final childName = p.basename(entity.path);
      if (entity is Directory) {
        await _encryptDirPlainToCrypt(
          srcPlainDir: entity.path,
          dstMount: dstMount,
          destParentDir: cryptDir.path,
          cryptDirName: childName,
          onProgress: onProgress,
        );
      } else if (entity is File) {
        final encName = dstMount.crypt.encryptFileName(childName);
        await CryptOperations(dstMount).encryptFileTo(
          entity.path,
          p.join(cryptDir.path, encName),
          onFileProgress: onProgress,
        );
      }
    }
  }

  /// Whether any source or target in the pasting scene is encrypted directory (need to walk crypt transmission).
  Future<bool> _pasteInvolvesCrypt() async {
    await _ensureCryptMountsLoaded();
    final dst = await _analyzeCryptDestDir(currentPath);
    if (dst.mount != null) return true;
    for (final sp in _clipboardPaths) {
      final src = await _analyzeCryptSource(sp);
      if (src.mount != null && src.isEncrypted) return true;
    }
    return false;
  }

  /// Reverse the total bytes of the statistical entry and the number of files as ** denominator for crypt pasting progress bar**.
  ///
  /// Unread entry at 0 (does not affect process, except that the entry does not contribute to progress).
  Future<({int bytes, int files})> _measureCryptSource(String path) async {
    try {
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        var bytes = 0;
        var files = 0;
        await for (final e in Directory(path).list(recursive: true, followLinks: false)) {
          if (e is File) {
            files++;
            try {
              bytes += await e.length();
            } catch (_) {}
          }
        }
        return (bytes: bytes, files: files);
      }
      if (type == FileSystemEntityType.file) {
        try {
          return (bytes: await File(path).length(), files: 1);
        } catch (_) {}
      }
    } catch (_) {}
    return (bytes: 0, files: 0);
  }

  /// Encrypted perceptive paste: Any source or target is in an encrypted directory and goes crypt transport.
  ///
  /// - only encrypt "specify -> Encrypted Directory"; reverse (encrypted file -> Normal Directory)** to move the original password**,
  /// Not automatically decrypt - This is the synonym of the product that the user explicitly requests (copy!= decryption).
  /// `_cryptAwareCopyOrMove`。
  ///
  /// Progress: The denominator takes the total bytes of all source entries (directories), molecules = completed source entry ** prefix and **
  /// + bytes processed within the current file. History achieves only "`totalBytes: 1`"
  ///`currentFileBytes: 0`, while crypt transfer is a flow-by-block reading and writing, single entry may take dozens of seconds.
  /// So the outer progress bar in the window only jumps between files. The inner progress bar is constant at 0, and the speed is constant "-"
  /// (User feedback: progress bar not in real time for copying files into encrypted folders)
  Future<void> _pasteCryptAware(BuildContext context, bool clearAfterPaste) async {
    final srcs = List<String>.from(_clipboardPaths);
    final isCut = _isCut;
    activeTab.isLoading = true;
    notifyListeners();

    // Pre-statistical denominator: total bytes / total number of files / current suffix and...
    final sizes = <int>[];
    final fileCounts = <int>[];
    for (final sp in srcs) {
      final m = await _measureCryptSource(sp);
      sizes.add(m.bytes);
      fileCounts.add(m.files);
    }
    var totalBytes = sizes.fold<int>(0, (a, b) => a + b);
    if (totalBytes <= 0) totalBytes = 1;
    var totalFileCount = fileCounts.fold<int>(0, (a, b) => a + b);
    if (totalFileCount <= 0) totalFileCount = srcs.length;
    final prefixBytes = <int>[];
    var runningBytes = 0;
    for (final s in sizes) {
      prefixBytes.add(runningBytes);
      runningBytes += s;
    }

    int processedFileCount = 0;
    int bytesDone = 0;
    // Slide window real-time speed: consistent with remote copying links to avoid a cumulative average rate of stagnation between files.
    final speedTracker = _TransferSpeedTracker(window: const Duration(seconds: 2));
    // Surgery: onFileProgress under 64KiB block calls extremely ciphertext (thousands of times per second of large files).
    // speedTracker.add is limited to every 50ms and avoids the explosion of a sample in the window slowing down the event cycle.
    int pendingSpeedDelta = 0;
    DateTime? lastSpeedUpdate;

    try {
      for (var i = 0; i < srcs.length; i++) {
        // Consistent with normal copying links: no further entry after "stop"
        // The entry that's being decrypted will run away and avoid leaving half-finished ciphertext.
        if (_isOperationCancelled) throw Exception('Cancelled');

        final sp = srcs[i];
        final plainName = p.basename(sp);
        final baseBytes = prefixBytes[i];
        final entryBytes = sizes[i];

        // Harmonize tectonic progress notifications to ensure consistency / bytesProcessed / spoke / eta.
        void emit(int currentFileBytes, int currentFileTotal) {
          final newBytesDone =
              (baseBytes + currentFileBytes).clamp(0, totalBytes);
          if (newBytesDone > bytesDone) {
            pendingSpeedDelta += newBytesDone - bytesDone;
            bytesDone = newBytesDone;
            final now = DateTime.now();
            if (lastSpeedUpdate == null ||
                now.difference(lastSpeedUpdate!) >= const Duration(milliseconds: 50)) {
              speedTracker.add(pendingSpeedDelta);
              pendingSpeedDelta = 0;
              lastSpeedUpdate = now;
            }
          }
          final pct = (bytesDone / totalBytes).clamp(0.0, 1.0);
          final speedMBs = speedTracker.currentMBs();
          final remainingBytes = totalBytes - bytesDone;
          final etaSeconds =
              speedMBs > 0 ? (remainingBytes / (1024 * 1024)) / speedMBs : 0.0;
          progressNotifier.value = FileOperationProgress(
            totalFiles: totalFileCount,
            currentFileIndex: processedFileCount + 1,
            currentFileName: plainName,
            percentage: pct,
            speedMBs: speedMBs,
            eta: Duration(seconds: etaSeconds.round()),
            totalBytes: totalBytes,
            bytesProcessed: bytesDone,
            currentFileBytes: currentFileBytes,
            currentFileTotal: currentFileTotal,
          );
        }

        // Entry starting with a frame: let the window display the current filename immediately (and overwrite "Preparing...").
        emit(0, entryBytes);

        await _cryptAwareCopyOrMove(
          source: sp,
          destFolder: currentPath,
          isCut: isCut,
          onProgress: emit,
        );

        // This entry is processed: align with prefix and endpoint to ensure that the overall progress is 100%
        // (directories go rename / branches that are both explicit and hard copying do not go back one by one).
        processedFileCount += fileCounts[i] > 0 ? fileCounts[i] : 1;
        pendingSpeedDelta += (baseBytes + entryBytes) - bytesDone;
        speedTracker.add(pendingSpeedDelta);
        pendingSpeedDelta = 0;
        bytesDone = (baseBytes + entryBytes).clamp(0, totalBytes);
        final endPct = (bytesDone / totalBytes).clamp(0.0, 1.0);
        final endSpeed = speedTracker.currentMBs();
        final endRemaining = totalBytes - bytesDone;
        progressNotifier.value = FileOperationProgress(
          totalFiles: totalFileCount,
          currentFileIndex: processedFileCount,
          currentFileName: plainName,
          percentage: endPct,
          speedMBs: endSpeed,
          eta: Duration(
            seconds: endSpeed > 0
                ? ((endRemaining / (1024 * 1024)) / endSpeed).round()
                : 0,
          ),
          totalBytes: totalBytes,
          bytesProcessed: bytesDone,
          currentFileBytes: entryBytes,
          currentFileTotal: entryBytes,
        );
      }
    } catch (e) {
      final cancelled = e.toString().contains('Cancelled');
      debugPrint('Crypt paste failed: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(cancelled
                ? L10n.of(context).msga45bac47
                : L10n.of(context).e1(e)),
            backgroundColor: cancelled ? null : Colors.redAccent,
          ),
        );
      }
    } finally {
      progressNotifier.value = null;
      // - `_isPasting` by `_pasteFileToTab` before entering this branch
      // Reset: Otherwise it will remain permanently in the true, `loadDirectory` 's remote->local flip.
      // Guards (`if (_isPasting) return;`) will be blocked and returned from the remote tab.
      // The directory will not be able to flip, in the form of "Immovable view on remote servers while browsing."
      _isPasting = false;
      _isOperationCancelled = false;
      activeTab.isLoading = false;
      notifyListeners();
    }
    if (clearAfterPaste) _clearActiveClipboard();
    await loadDirectory(currentPath, showLoading: false, clearCache: true);
    notifyListeners();
  }

  Future<void> openFile(
    BuildContext context,
    String path, {
    bool forceNative = false,
    bool isRemoteStream = false,
    /// List of images in the same directory (both original and virtual) ... for encryption of directories: viewers can pass through
    /// `displayPathResolver` is rendered on a decryption basis to support the right and left slide switch.
    List<String>? siblingPaths,
    /// Display name with long [siblingPaths] (real filename after encryption entries have been decrypted).
    List<String>? siblingNames,
  }) async {
    _highlightedPaths.clear();
    _highlightedPaths.add(path);
    notifyListeners();
    Timer(const Duration(milliseconds: 2000), () {
      if (_highlightedPaths.remove(path)) {
        notifyListeners();
      }
    });

    // Zip:// Virtual Path (condensed package entry): Uncompress to a temporary directory and open by extension.
    // It must be placed before all local/remote/encrypted links -- virtual paths cannot withstand any real file system.
    if (path.startsWith('zip://')) {
      await openZipEntry(context, path);
      return;
    }

    // Local real archive: access to zip://virtual view of tab browsing (consistent with click archives on the page).
    // This is the entry point for category pages (compressed categories)/latest list/global search/collective folders.
    //
    // "Open With" limiter: Compressor package ** Unlock "open With" window ** (no longer Default)
    // Use the built-in compressor for the app) - The selection application enters a Zip virtual view and selects an external application
    // Give it to the outside by package/system selection; "Always" remember by extension and not play again next time.
    // (It has to be judged in this branch: before the end of a single window branch, return.)
    final bool isLocalArchive = !isRemoteStream &&
        !path.startsWith('remote://') &&
        !path.startsWith('cryptremote://') &&
        !path.startsWith('http') &&
        FileUtils.isArchive(path) &&
        !activeTab.isRemote &&
        File(path).existsSync();
    if (isLocalArchive) {
      final archiveExt = FileUtils.effectiveExtensionWithDot(path);
      final savedAction = PreferencesService.getDefaultOpenAction(archiveExt);
      if (savedAction != null && savedAction.startsWith('external:')) {
        // An external application has been remembered: straight ahead (before the compressed branch before openAction processing)
        await openWithSystemChooser(
          path,
          packageName: savedAction.substring('external:'.length),
        );
        return;
      }
      if (savedAction == 'external') {
        await openWithSystemChooser(path);
        return;
      }
      if (savedAction == null && !_skipOpenWithDialog) {
        final choice = await showOpenWithAppChoiceDialog(context, path);
        if (choice == null || !context.mounted) return;
        if (choice.isNative) {
          if (choice.always) {
            await PreferencesService.saveDefaultOpenAction(
                archiveExt, 'native');
          }
          // Select application: Continue to follow the zip virtual view (the application 's built-in opening for archives)
        } else {
          final pkg = choice.app!.packageName;
          if (choice.always) {
            await PreferencesService.saveDefaultOpenAction(
                archiveExt, 'external:$pkg');
          }
          await openWithSystemChooser(path, packageName: pkg);
          return;
        }
      }
    }
    //
    // Navigator protocol is exactly the same as "open position" -- ** in click event
    // Synchronize the start of loadDirectory, first write content into tab 's provider state and then make a page
    // Toggle** (loading and cutting tab functions separate from each other without relying on each other's time order):
    // 1) loadDirectory(zip://) is a pure provider state written (activeTab.currentPath/
    // currentFiles) does not depend on whether the page is mounted, and the content must be in place when it returns;
    // 2) setNavigateToBrowseTab (true) takes an established cut tab channel (internal mandatory notification, even if
    // Notifier residual True can trigger HomeScreen consumption again; didChangeDependencies
    // The old tunnels can be cut in the same direction -- both roads are responsible for cutting tabs and not carrying loading duties.
    // 3) popUntil Closes the shell/full screen page. Page views at popUntil and _switchTab(1)
    // They're all no-ops. The content is in place and the behavior remains the same.
    //
    // pendingBrowse + HomeScreen postFrame "Asynchronous Consumption" from v2.
    // After the ValueNotifier reconstruction - > microtask- > postFrame asynchronous accelerator,
    // Any ring has been stolen, notifier (home_screen.didChangeDependencies) and only Boolean.
    // Consumption feed, or zeroier residual True ValueNotifier is no longer notified
    // They'll be thrown away silently -- in the form of "Cutting to the page but stopping at the root directory/in situ."
    if (isLocalArchive) {
      // Zip parsing failed by prompting and retreating the zip parent directory in _loadZipDirectory; swallowing here
      // loadDirectory possible deviations (with init defense) to ensure that navigation continues.
      try {
        await loadDirectory(FileUtils.buildZipVirtualPath(path, ''));
      } catch (_) {}
      if (!context.mounted) return;
      // - Must use Navigator.of (context) instead of root navigatorKey: the trigger page may be hung
      // ShellNavigator ** Shell Embedded Navigator** (Media directory Pages, etc.) - Root navigatorKey
      // popUntil for it is no-op, the category shell cannot be collected. Use the trigger page's own context sequence
      // Looking up for the nearest Navigator (consistent with "open position" custom intent_handler):
      // Navigator (pop to transparency base) in the shell page, root Navigator on the full screen, all correct.
      Navigator.of(context).popUntil((r) => r.isFirst);
      setNavigateToBrowseTab(true);
      return;
    }

    // Encryption session unlock door: ** Local encrypted file** must have unlocked the safe before opening this session.
    // Remote files (remote:// / remote tab/ current URL) do not touch local encryption and skip locks.
    if (!isRemoteStream &&
        !path.startsWith('remote://') &&
        !path.startsWith('http') &&
        !activeTab.isRemote) {
      if (await _needsLocalCryptAccess(path) && !await _ensureVaultSession(context)) {
        return;
      }
    }

    // Remote encryption of files (client decrypted, v1 read only): the safe must have been unlocked in this session and then passed
    // Crypt Fluid Service "Break Remote ciphertext Local Decrypt" plays/see.
    if (path.startsWith('cryptremote://')) {
      if (!await _ensureVaultSession(context)) return;
      // - There may be entries in the encrypted directory** that are no longer encrypted** (decoded back to text, or handwritten)
      // Normal files: their names can't be decrypted to the same end of a round trip.
      // Decrypting will only fail. This situation returns to normal remote file open links (remote flow/download).
      if (!_remoteCryptPathIsCiphertext(path)) {
        await openFile(context, _asPlainRemotePath(path), forceNative: forceNative);
        return;
      }
      await _openRemoteCryptFile(
        context,
        path,
        siblingPaths: siblingPaths,
        siblingNames: siblingNames,
      );
      return;
    }

    // IM Additional Suffix (`app.apk.1`)-> Normalized; True reading and writing is still original.
    final ext = FileUtils.effectiveExtensionWithDot(path);

    String targetPath = path;

    // Remote streaming URL (WebDAV HTTP URL): open directly with isRemote flag
    if (isRemoteStream) {
      final streamExt = FileUtils.effectiveExtensionWithDot(path);
      final streamMime = lookupMimeType(streamExt) ?? '';
      if (streamMime.startsWith('video/')) {
        Navigator.push(context, MaterialPageRoute(builder: (_) => VideoPlayerScreen(videoPath: path, isRemote: true)));
      } else if (streamMime.startsWith('audio/')) {
        Navigator.push(context, MaterialPageRoute(builder: (_) => AudioPlayerScreen(audioPath: path, title: p.basenameWithoutExtension(path), isRemote: true)));
      } else {
        await openFileNatively(
          context,
          targetPath,
          siblingPaths: siblingPaths,
          siblingNames: siblingNames,
        );
      }
      return;
    }

    // Extract the real path used for hasNativeViewer checks before remote processing (remote://examining actual file paths)
    String checkPath = path;
    if (path.startsWith('remote://')) {
      final uriPart = path.substring('remote://'.length);
      final sepIdx = uriPart.indexOf('|');
      if (sepIdx >= 0) checkPath = uriPart.substring(sepIdx + 1);
    }
    final checkExt = FileUtils.effectiveExtensionWithDot(checkPath);

    String? openAction;
    // Remembered "Always" external application package name (default `external:<packageName>`)
    String? defaultExternalPkg;
    if (forceNative) {
      openAction = 'native';
    } else {
      final defaultAction = PreferencesService.getDefaultOpenAction(checkExt);
      if (defaultAction != null && defaultAction.startsWith('external:')) {
        openAction = 'external';
        defaultExternalPkg = defaultAction.substring('external:'.length);
      } else if (defaultAction == 'external') {
        openAction = 'external';
      }
    }

    // Process remote paths in remote:// format (media files from custom shortcut scans)
    if (path.startsWith('remote://')) {
      try {
        final uriPart = path.substring('remote://'.length);
        final separatorIndex = uriPart.indexOf('|');
        if (separatorIndex < 0) return;
        final connectionId = uriPart.substring(0, separatorIndex);
        final remotePath = uriPart.substring(separatorIndex + 1);
        final fileName = p.basename(remotePath);
        final fileExt = FileUtils.effectiveExtensionWithDot(fileName);
        final fileMime = lookupMimeType(fileExt) ?? '';
        final isVideoFile = fileMime.startsWith('video/');
        final isAudioFile = fileMime.startsWith('audio/');

        final connections = NetworkConnectionsService.getConnections();
        final conn = connections.where((c) => c.id == connectionId).firstOrNull;
        if (conn == null) {
          debugPrint('Remote connection not found: $connectionId');
          return;
        }

        final remoteClient = createRemoteClient(conn);
        await remoteClient.connect();

        // Media file: Both "open" and "open..." are played in a stream.
        // "Open" -> the app built-in player; "Open with..." ->System Selector (VLC etc. can also be played streamed)
        if (isVideoFile || isAudioFile) {
          // Give priority to direct flow URL (WebDAV support HTTP stream)
          final streamUrl = await remoteClient.getStreamUrl(remotePath);
          if (streamUrl != null) {
            if (openAction == 'external') {
              // External open: Remembered "always" should be applied straight, otherwise the system chooser
              await openWithSystemChooser(streamUrl, mimeType: fileMime, packageName: defaultExternalPkg);
              await remoteClient.disconnect();
              return;
            }
            // WebDAV current play: maintain connection until the play is finished (cleaned by GC)
            // Same entry for video/ audio: same directory list (video playlist, audio SongModel queue)
            await _openRemoteMediaWithPlaylist(
              context,
              streamUrl: streamUrl,
              connectionId: connectionId,
              remotePath: remotePath,
              listClient: remoteClient,
              isVideo: isVideoFile,
              title: p.basenameWithoutExtension(fileName),
            );
            return;
          }

          // Non-HTTP flow protocol (FTP/SFTP etc.): via local proxy server
          RemoteClient? seekClient;
          try {
            // An independent connection is used to read randomly as needed (draw the progress bar) and download the session in the back-office order.
            // Avoiding an unsafe smbj single session; the agent disoses these two separate connections.
            // Without prejudice to remote page views/labelling sessions.
            seekClient = createRemoteClient(conn);
            await seekClient.connect();
            // Take file size to support a seek flow (for progress bar/draw progress bar).
            int? fileSize;
            try {
              final size = await remoteClient.getFileSize(remotePath)
                  .timeout(const Duration(seconds: 5));
              if (size > 0) fileSize = size;
            } catch (_) {
              fileSize = null;
            }
            final proxyUrl = await RemoteStreamingService.instance.startStreaming(
              remoteClient, remotePath, fileName,
              fileSize: fileSize,
              seekClient: seekClient,
            );
            if (openAction == 'external') {
              // External open (fluentable playing VLC etc.): Remember application straight, otherwise pop system selection
              await openWithSystemChooser(proxyUrl, mimeType: fileMime, packageName: defaultExternalPkg);
              return;
            }
            // Unified video/audio entry: with directory list (formerly naked video here, modified by leak)
            await _openRemoteMediaWithPlaylist(
              context,
              streamUrl: proxyUrl,
              connectionId: connectionId,
              remotePath: remotePath,
              listClient: remoteClient,
              isVideo: isVideoFile,
              title: p.basenameWithoutExtension(fileName),
            );
            return;
          } catch (e) {
            debugPrint('Failed to start remote streaming proxy; falling back to download mode: $e');
            if (seekClient != null) { try { await seekClient.disconnect(); } catch (_) {} }
          }
        }

        // Non-media file (MIME unknown): remote:// path cannot be installed by the system/compress package viewer
        // Read directly and must be downloaded to the local cache and verified before being opened locally.
        if (!isVideoFile && !isAudioFile) {
          try {
            final localPath = await _downloadRemoteFileVerified(
              remoteClient,
              remotePath,
              fileName,
              progressContext: context,
            );
            targetPath = localPath;
            await remoteClient.disconnect();
            if (openAction == 'external') {
              // "Always" default stored: no createChooser set, hand system solver default application
              await openWithSystemChooser(
                targetPath,
                mimeType: lookupMimeType(fileExt) ?? '*/*',
                packageName: defaultExternalPkg,
              );
            } else {
              await openFileNatively(
                context,
                targetPath,
                showTypePickerForUnknown: true,
                siblingPaths: siblingPaths,
                siblingNames: siblingNames,
              );
            }
            return;
          } catch (e) {
            await remoteClient.disconnect();
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(L10n.of(context).e26(e))),
              );
            }
            return;
          }
        }
        await remoteClient.disconnect();
      } catch (e) {
        debugPrint('Failed to open remote path file: $e');
      }
    }

    // Remote file: Use a streaming proxy to achieve border cache side play.
    //
    // - The decision cannot be based on `activeTab.isRemote`: the user stays in a remote tab, "latest" page/
    // encryption page / Global search and other portals still enter ** Local absolute path**, which is mistaken for remote file:
    // - Local pdf/ txt->Play "open mode"-- take the path and download it remotely - > 0 bytes--
    // "Open failed: Remote file download incomplete (local 0 bytes) cannot be opened";
    // - Local audio video - > go local proxy streaming - ~ agent can never wait for data - - always "cached"/blackscreen.
    // Locally real files follow local links (e. g. remote path / media/... not available locally).
    // Decision = "Semantic is a local archive" (reply `_isPathOnLocalStorage`, with loadDirectory)
    // ** or ** "This machine does exist."
    final isLocalFile = _isPathOnLocalStorage(path) ||
        (!path.startsWith('remote://') &&
            !path.startsWith('http') &&
            File(path).existsSync());
    if (!isLocalFile && activeTab.isRemote && activeTab.remoteClient != null) {
      try {
        final fileMime = lookupMimeType(ext) ?? '';
        final isVideoFile = fileMime.startsWith('video/');
        final isAudioFile = fileMime.startsWith('audio/');
        final remoteClient = activeTab.remoteClient!;

        // Media file: Both "open" and "open..." are played in a stream.
        if (isVideoFile || isAudioFile) {
          // Give priority to direct flow URL (WebDAV support HTTP stream)
          final streamUrl = await remoteClient.getStreamUrl(path);
          if (streamUrl != null) {
            if (openAction == 'external') {
              // External open: Remembered "always" should be applied straight, otherwise the system chooser
              await openWithSystemChooser(streamUrl, mimeType: fileMime, packageName: defaultExternalPkg);
              return;
            }
            // Direct stream play - no download required.
            // Video/audio integration portal: with directory media (lists were previously created only in the remote < prefix section > )
            // Videos (real server path) from the remote viewing page are not listed; no audio entry is available
            final conn = activeTab.remoteConnection;
            if (conn != null) {
              await _openRemoteMediaWithPlaylist(
                context,
                streamUrl: streamUrl,
                connectionId: conn.id,
                remotePath: path,
                listClient: remoteClient,
                isVideo: isVideoFile,
                title: p.basenameWithoutExtension(path),
              );
            } else if (isVideoFile) {
              Navigator.push(context, MaterialPageRoute(builder: (_) => VideoPlayerScreen(videoPath: streamUrl, isRemote: true)));
            } else {
              Navigator.push(context, MaterialPageRoute(builder: (_) => AudioPlayerScreen(audioPath: streamUrl, title: p.basenameWithoutExtension(path), isRemote: true)));
            }
            return;
          }

          // Non-HTTP flow protocol (FTP/SFTP etc.): Batchside play via local proxy server
          RemoteClient? downloadClient;
          RemoteClient? seekClient;
          try {
            // Retrieve file size from the current file list to avoid getFileSize network calls (available at 10-15s)
            final fileItem = currentFiles.where((f) => f.path == path).firstOrNull;
            final knownSize = (fileItem != null && fileItem.size > 0) ? fileItem.size : null;
            // Use stand-alone connections (download + seek each) for current transmissions to avoid the player turning off
            // Cannot initialise Evolution's mail component.
            // Remote file list becomes empty.
            final conn = activeTab.remoteConnection!;
            downloadClient = createRemoteClient(conn);
            await downloadClient.connect();
            seekClient = createRemoteClient(conn);
            await seekClient.connect();
            final proxyUrl = await RemoteStreamingService.instance.startStreaming(
              downloadClient, path, p.basename(path),
              fileSize: knownSize,
              seekClient: seekClient,
            );
            if (openAction == 'external') {
              // External open: Remember application straight, otherwise pop system selection
              await openWithSystemChooser(proxyUrl, mimeType: fileMime, packageName: defaultExternalPkg);
              return;
            }
            // SMB / FTP & SFTP by proxy flow, video/audio integration entrance
            await _openRemoteMediaWithPlaylist(
              context,
              streamUrl: proxyUrl,
              connectionId: conn.id,
              remotePath: path,
              listClient: remoteClient,
              isVideo: isVideoFile,
              title: p.basenameWithoutExtension(path),
            );
            return;
          } catch (e) {
            debugPrint('Failed to start streaming proxy; falling back to download mode: $e');
            // Disconnect established stand-alone connections before retreating to avoid leaks
            if (downloadClient != null) { try { await downloadClient.disconnect(); } catch (_) {} }
            if (seekClient != null) { try { await seekClient.disconnect(); } catch (_) {} }
          }
        }

        // Non-media file: check the saved default opening action to avoid playing "opening mode" every time.
        // After the user first selects (e.g. "Always open a image with the app"), the same extension file is opened directly.
        // Don't repeat the window.
        if (!isVideoFile && !isAudioFile) {
          try {
            final fileName = p.basename(path);
            final fileExt = FileUtils.effectiveExtensionWithDot(path);

            // Read the default open action saved by the user (by extension)
            final savedAction = PreferencesService.getDefaultOpenAction(fileExt);

            String selectedType; // 'external' or 'native'
            String? builtInType;
            // Remembered "Always" external application package name (default value `external:<packageName>`)
            String? savedExternalPkg;

            if (savedAction != null && savedAction.startsWith('external:')) {
              // External application is remembered: straight to the application, no windows.
              selectedType = 'external';
              savedExternalPkg = savedAction.substring('external:'.length);
            } else if (savedAction == 'external') {
              selectedType = 'external';
            } else if (savedAction != null &&
                ['text', 'image', 'audio', 'video'].contains(savedAction)) {
              // Saved specific built-in type: opened directly by type, both windows skipped
              selectedType = 'native';
              builtInType = savedAction;
            } else if (savedAction == 'native') {
              // Selected "Always open with the app" without saving specific type: Skipped OpenWithSheet, directly selected type
              selectedType = 'native';
            } else {
              // First opening: unified "open mode" window (ES style, the app default ticking)
              final choice = await showOpenWithAppChoiceDialog(
                context,
                path,
                mimeType: fileMime.isEmpty ? null : fileMime,
              );

              if (choice == null || !context.mounted) return;

              if (choice.isNative) {
                if (choice.always) {
                  await PreferencesService.saveDefaultOpenAction(
                      fileExt, 'native');
                }
                selectedType = 'native';
              } else {
                final pkg = choice.app!.packageName;
                if (choice.always) {
                  await PreferencesService.saveDefaultOpenAction(
                      fileExt, 'external:$pkg');
                }
                selectedType = 'external';
                savedExternalPkg = pkg;
              }
            }

            if (selectedType == 'external') {
              // The external application must first take the file locally and turn it on to the external application.
              final localPath = await _downloadRemoteFileVerified(
                remoteClient,
                path,
                fileName,
                progressContext: context,
              );
              if (context.mounted) {
                final mime = fileMime.isEmpty ? '*/*' : fileMime;
                if (savedExternalPkg != null) {
                  // Remember application straight to
                  await openWithSystemChooser(
                    localPath,
                    mimeType: mime,
                    packageName: savedExternalPkg,
                  );
                } else {
                  await openWithSystemChooser(localPath, mimeType: mime);
                }
              }
              return;
            }

            // selectedType = 'native': the app opens
            if (builtInType == null) {
              builtInType = await showModalBottomSheet<String>(
                context: context,
                backgroundColor: Theme.of(context).scaffoldBackgroundColor,
                shape: const RoundedRectangleBorder(
                  borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
                ),
                builder: (ctx) => PickFileTypeSheet(
                  fileName: fileName,
                  fileExtension: fileExt,
                ),
              );

              if (builtInType == null || !context.mounted) return;
            }

            // Video/ Audio streaming, without downloading to local caches
            if (builtInType == 'video' || builtInType == 'audio') {
              await _openBuiltInByType(context, path, builtInType);
              return;
            }

            // Image: Construct a list of remote directory images to be sent to ImageViewerScreen,
            // Lets right and left slide through images of the entire remote directory (rather than only currently cached singles).
            if (builtInType == 'image') {
              final conn = activeTab.remoteConnection;
              if (conn != null) {
                const imageExts = [
                  '.jpg', '.jpeg', '.png', '.gif', '.bmp',
                  '.webp', '.heic', '.heif', '.avif',
                ];
                final remoteImages = currentFiles
                    .where((f) =>
                        !f.isDirectory &&
                        imageExts.contains(
                            FileUtils.effectiveExtensionWithDot(f.path)))
                    .map((f) => 'remote://${conn.id}|${f.path}')
                    .toList();
                final currentRemote = 'remote://${conn.id}|$path';
                if (context.mounted) {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => ImageViewerScreen(
                        imagePath: currentRemote,
                        siblingPaths: remoteImages,
                      ),
                    ),
                  );
                }
                return;
              }
            }

            // Other type (text/PDF et al.): open with built-in viewer after download
            final localPath = await _downloadRemoteFileVerified(
              remoteClient,
              path,
              fileName,
              progressContext: context,
            );
            if (context.mounted) {
              await _openBuiltInByType(context, localPath, builtInType);
            }
            return;
          } catch (e) {
            debugPrint('Failed to download/open remote non-media file: $e');
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(L10n.of(context).e26(e))),
              );
            }
            return;
          }
        }
      } catch (e) {
        debugPrint('Failed to download remote file: $e');
      }
    }

    if (isRestrictedPath(path) && !FileUtils.isTextOrCode(path)) {
      try {
        final tempDir = Directory('/storage/emulated/0/.nfile_temp');
        if (!tempDir.existsSync()) {
          tempDir.createSync(recursive: true);
        }
        final tempPath = p.join(tempDir.path, 'temp_restricted_${DateTime.now().millisecondsSinceEpoch}_${p.basename(path)}');
        var shellCopied = false;
        try {
          await RootShizukuService.copyItem(path, tempPath, useRoot: activeTab.useRootMode);
          shellCopied = File(tempPath).existsSync();
        } catch (e) {
          debugPrint('Shell/SAF copy failed for restricted file: $e');
        }
        // shell/SAF Reverses the zero wide character variant (Dart IO) when the channel is not available or fails.
        if (!shellCopied) {
          await tryCopyViaRestrictedVariants(path, tempPath);
        }
        if (File(tempPath).existsSync()) {
          targetPath = tempPath;
        }
      } catch (e) {
        debugPrint('Error creating temporary copy for restricted file: $e');
      }
    }

    // Local encrypted files (except audio/ photo): temporarily decrypt to a real file on disk.
    //
    // All of the following branches are determined by **extension/file presence** and `path` from crypt view
    // Yes ** Only virtual explicit paths exist in the view ** (ciphertext on disk).
    // "The in situ encrypted apk hits the non-bomber." "External application tip file does not exist."
    // Audio Video / Photo released as `_materializeLocalCryptFileWithFeedback`, continues streaming decrypted links.
    //
    // - This paragraph** must be visible to users**: Decrypting is a time-consuming move, and waiting users will think "no point."
    // And leave the page (for more details, see comments on `_materializeLocalCryptFileWithFeedback`).
    if (!activeTab.isRemote &&
        !path.startsWith('http') &&
        !path.startsWith('remote://') &&
        !path.startsWith('cryptremote://')) {
      final materialized =
          await _materializeLocalCryptFileWithFeedback(context, targetPath);
      if (materialized == null) {
        // Decrypt failed: Users have been alerted, here must ** abort** - one that will not exist further down
        // The path was thrown to the installer/outside application, and the symptoms were "installation of the package failed", which could be misconstrued as broken.
        return;
      }
      targetPath = materialized;
    }

    // Default/window selected "open with external application"
    if (openAction == 'external') {
      if (defaultExternalPkg != null) {
        // "Always" remembered external application: straight (Application autoback system selection when not available)
        await openWithSystemChooser(targetPath, packageName: defaultExternalPkg);
      } else {
        await openWithSystemChooser(targetPath);
      }
      return;
    }

    // forceNative: From Open... Select the app to open, forcing it to open with a built-in viewer
    if (forceNative) {
      await openFileNatively(
        context,
        targetPath,
        showTypePickerForUnknown: true,
        siblingPaths: siblingPaths,
        siblingNames: siblingNames,
      );
      return;
    }

    // Universal default action check
    // - Before referring to the APK/hasNativeViewer branch: it's also used to judge the lower uniform window branch.
    // "Has the extension been defaulted?"
    final defaultAction = PreferencesService.getDefaultOpenAction(ext);

    // The " Skip Open" dialogue box closes (default) and the extension** does not exist** Default open:
    // Each opening is preceded by a single "open with" window (ES style: this applies the default tick + external application list
    // + Always/ Only this time) ... browse pages / categories / Recent / Collections and other entrances to walk together openFile;
    // - must be in front of the APK branch - APK (.apk/.xapk...)** window selection without default**,
    // No more defaulting to the built-in installer. Select "Always" and no more playing in the same format.
    if (defaultAction == null && !_skipOpenWithDialog) {
      final choice = await showOpenWithAppChoiceDialog(context, targetPath);
      if (choice != null && context.mounted) {
        if (choice.isNative) {
          if (choice.always) {
            await PreferencesService.saveDefaultOpenAction(ext, 'native');
          }
          if (ApkInstallerService.isApk(targetPath)) {
            // The app opens APK = built-in installer (maintains semantic "choice mode" settings)
            if (PreferencesService.getApkOpenMode() == 'chooser') {
              await openWithSystemChooser(
                targetPath,
                mimeType: 'application/vnd.android.package-archive',
              );
            } else {
              await ApkInstallerService.installApk(context, targetPath);
            }
          } else {
            await openFileNatively(
              context,
              targetPath,
              showTypePickerForUnknown: true,
              siblingPaths: siblingPaths,
              siblingNames: siblingNames,
            );
          }
        } else {
          final pkg = choice.app!.packageName;
          if (choice.always) {
            await PreferencesService.saveDefaultOpenAction(ext, 'external:$pkg');
          }
          await openWithSystemChooser(targetPath, packageName: pkg);
        }
      }
      return;
    }

    // APK (including .xapk/.apks/.apkm/.aab bundles): prefer the built-in installer,
    // even if the user has set "external open" as the default. Avoid the system chooser and the "open with" prompt.
    if (ApkInstallerService.isApk(targetPath)) {
      if (PreferencesService.getApkOpenMode() == 'chooser') {
        // System Selector Mode: Hand over to third party installer (batch installation, etc.)
        await openWithSystemChooser(targetPath, mimeType: 'application/vnd.android.package-archive');
      } else {
        await ApkInstallerService.installApk(context, targetPath);
      }
      return;
    }

    if (hasNativeViewer(targetPath)) {
      if (defaultAction == 'native') {
        await openFileNatively(
          context,
          targetPath,
          siblingPaths: siblingPaths,
          siblingNames: siblingNames,
        );
        return;
      } else if (const ['text', 'audio', 'video', 'image'].contains(defaultAction)) {
        // Specific built-in type saved: Open directly with application inside viewer
        // siblingPaths: If a user saves the image by default, it will be possible to open it as an image.
        // This branch is the only entry, drops the list = encrypted images become "1 of 1".
        await _openBuiltInByType(
          context,
          targetPath,
          defaultAction!,
          siblingPaths: siblingPaths,
          siblingNames: siblingNames,
        );
        return;
      }
    }

    // Default: Open with built-in viewer
    await openFileNatively(
      context,
      targetPath,
      siblingPaths: siblingPaths,
      siblingNames: siblingNames,
    );
  }

  Future<void> moveItem(BuildContext context, String sourcePath, String destFolderPath, {bool showToast = true}) async {
    final name = p.basename(sourcePath);
    final destPath = p.join(destFolderPath, name);

    if (sourcePath == destPath || destFolderPath.startsWith(sourcePath + p.separator)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Cannot move a folder into itself or the same location')),
      );
      return;
    }

    // Encryption perceptive movement (cut): either source or target takes a crypt transfer while encrypting the directory (Automated add/ decryption).
    if (!activeTab.isRemote) {
      final cryptSrc = await _analyzeCryptSource(sourcePath);
      final cryptDst = await _analyzeCryptDestDir(destFolderPath);
      if ((cryptSrc.mount != null && cryptSrc.isEncrypted) || cryptDst.mount != null) {
        // (a) Set up a safe-deposit limiter only for "expressly exported" (source coded to be located in an unencrypted area);
        // Moving into an encrypted directory triggers auto-encryption, which is "protective direction", free of authentication (2026-10-02),
        // The same caliber as the encryption entrances. Source, target is kept in the encryption area so that it can still be verified.
        final bool isPlainExit = cryptSrc.mount != null && cryptSrc.isEncrypted;
        if (isPlainExit && !await _ensureVaultSession(context)) return;
        await _cryptAwareCopyOrMove(
          source: sourcePath,
          destFolder: destFolderPath,
          isCut: true,
        );
        if (showToast && context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).msg05d3c93c)),
          );
        }
        return;
      }
    }

    final destDir = Directory(destFolderPath);
    if (!destDir.existsSync()) {
      await destDir.create(recursive: true);
    }

    activeTab.isLoading = true;
    notifyListeners();

    try {
      final isDir = FileSystemEntity.isDirectorySync(sourcePath);
      if (isRestrictedPath(sourcePath) || isRestrictedPath(destFolderPath)) {
        await RootShizukuService.moveItem(sourcePath, destPath, useRoot: activeTab.useRootMode);
      } else {
        if (isDir) {
          final sourceDir = Directory(sourcePath);
          final destDir = Directory(destPath);
          if (!destDir.existsSync()) {
            await destDir.create(recursive: true);
          }
          try {
            await sourceDir.rename(destPath);
          } catch (e) {
            await _copyDirectory(sourceDir, destDir);
            await sourceDir.delete(recursive: true);
          }
        } else {
          final sourceFile = File(sourcePath);
          final destFile = File(destPath);
          try {
            if (destFile.existsSync()) {
              await destFile.delete();
            }
            await sourceFile.rename(destPath);
          } catch (e) {
            await sourceFile.copy(destPath);
            await sourceFile.delete();
          }
        }
      }
      
      // Cut media lists as soon as possible after moving successful to prevent file residues of category pages from being removed
      MediaProvider.instance?.pruneDeletedMediaPaths([sourcePath]);

      if (showToast) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Moved $name')),
        );
      }
    } catch (e) {
      debugPrint('Error moving item: $e');
      if (showToast) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).e5(e))),
        );
      }
    }

    // Just a moment to make sure the file system is updated.
    await Future.delayed(const Duration(milliseconds: 500));

    // Refresh target directory 's tab
    for (int i = 0; i < _tabs.length; i++) {
      if (_tabs[i].currentPath == destFolderPath) {
        await loadDirectoryForTab(i, destFolderPath, showLoading: false, clearCache: true);
        break;
      }
    }
    // Refresh source directory (if the source directory is other tab currently open)
    final sourceDir = p.dirname(sourcePath);
    if (sourceDir != destFolderPath) {
      for (int i = 0; i < _tabs.length; i++) {
        if (_tabs[i].currentPath == sourceDir) {
          await loadDirectoryForTab(i, sourceDir, showLoading: false, clearCache: true);
          break;
        }
      }
    }
  }

  Future<void> _copyDirectory(Directory source, Directory destination) async {
    await for (var entity in source.list(recursive: false)) {
      if (entity is Directory) {
        final newDirectory = Directory(p.join(destination.absolute.path, p.basename(entity.path)));
        await newDirectory.create();
        await _copyDirectory(entity.absolute, newDirectory);
      } else if (entity is File) {
        await entity.copy(p.join(destination.path, p.basename(entity.path)));
      }
    }
  }

  Future<void> copyItem(BuildContext context, String sourcePath, String destFolderPath, {bool showToast = true}) async {
    final name = p.basename(sourcePath);
    final destPath = p.join(destFolderPath, name);

    if (sourcePath == destPath || destFolderPath.startsWith(sourcePath + p.separator)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Cannot copy a folder into itself or the same location')),
      );
      return;
    }

    // Encryption perceptive copy: either source or target takes a crypt transfer while encoded directory (Automated add/ decryption).
    if (!activeTab.isRemote) {
      final cryptSrc = await _analyzeCryptSource(sourcePath);
      final cryptDst = await _analyzeCryptDestDir(destFolderPath);
      if ((cryptSrc.mount != null && cryptSrc.isEncrypted) || cryptDst.mount != null) {
        // (a) Set up a safe-deposit limiter only for "expressly exported" (source coded to be located in an unencrypted area);
        // Moving into an encrypted directory triggers auto-encryption, which is "protective direction", free of authentication (2026-10-02),
        // The same caliber as the encryption entrances. Source, target is kept in the encryption area so that it can still be verified.
        final bool isPlainExit = cryptSrc.mount != null && cryptSrc.isEncrypted;
        if (isPlainExit && !await _ensureVaultSession(context)) return;
        await _cryptAwareCopyOrMove(
          source: sourcePath,
          destFolder: destFolderPath,
          isCut: false,
        );
        if (showToast && context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).msgb7e3a1c2)),
          );
        }
        return;
      }
    }

    final destDir = Directory(destFolderPath);
    if (!destDir.existsSync()) {
      await destDir.create(recursive: true);
    }

    activeTab.isLoading = true;
    notifyListeners();

    try {
      final isDir = FileSystemEntity.isDirectorySync(sourcePath);
      if (isRestrictedPath(sourcePath) || isRestrictedPath(destFolderPath)) {
        await RootShizukuService.copyItem(sourcePath, destPath, useRoot: activeTab.useRootMode);
      } else {
        if (isDir) {
          final sourceDir = Directory(sourcePath);
          final destDir = Directory(destPath);
          if (!destDir.existsSync()) {
            await destDir.create(recursive: true);
          }
          await _copyDirectory(sourceDir, destDir);
        } else {
          final sourceFile = File(sourcePath);
          final destFile = File(destPath);
          if (destFile.existsSync()) {
            await destFile.delete();
          }
          await sourceFile.copy(destPath);
        }
      }
      
      if (showToast) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Copied $name')),
        );
      }
    } catch (e) {
      debugPrint('Error copying item: $e');
      if (showToast) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).e6(e))),
        );
      }
    }

    // Just a moment to make sure the file system is updated.
    await Future.delayed(const Duration(milliseconds: 500));

    // Refresh target directory 's tab
    for (int i = 0; i < _tabs.length; i++) {
      if (_tabs[i].currentPath == destFolderPath) {
        await loadDirectoryForTab(i, destFolderPath, showLoading: false, clearCache: true);
        break;
      }
    }
  }

  @override
  void dispose() {
    _persistTabsDebounce?.cancel();
    _remoteSourceChangedController.close();
    _navigateToBrowseTabNotifier.dispose();
    _settingsSearchRequestNotifier.dispose();
    _quickActionRequestNotifier.dispose();
    super.dispose();
  }

}


/// Progress notifier for backstage mode perception.
///
/// When [backgroundMode] is true (user clicking behind "backstage"), all non-null progress assigns
/// All will be ignored to avoid a re-ejection of the progress dialog. Setup null is always in effect to close the dialogue box.
//[backgroundMode] needs to be reset to false.
class _BackgroundAwareProgressNotifier extends ValueNotifier<FileOperationProgress?> {
  bool backgroundMode = false;
  VoidCallback? onClosed;

  _BackgroundAwareProgressNotifier() : super(null);

  @override
  set value(FileOperationProgress? newValue) {
    // Ignore non-null attributions under backstage mode; null is always valid (for closing dialogue box)
    if (backgroundMode && newValue != null) return;
    super.value = newValue;
    // Progress empty (transmission end/ cancellation)->Synchronous cleanup status and floating window buttons disappear
    if (newValue == null) onClosed?.call();
  }
}


class FileOperationProgress {
  final int totalFiles;
  final int currentFileIndex;
  final String currentFileName;
  final double percentage; // 0.0 to 1.0
  final double speedMBs; // MB/s
  final Duration eta;
  final int totalBytes;
  final int bytesProcessed;
  final int currentFileBytes; // The current file has been processed bytes (window inner progress bar progress)
  final int currentFileTotal; // Total bytes of the current file (inner progress bar denominator, 0 = unknown/non-byte operation)

  FileOperationProgress({
    required this.totalFiles,
    required this.currentFileIndex,
    required this.currentFileName,
    required this.percentage,
    required this.speedMBs,
    required this.eta,
    required this.totalBytes,
    required this.bytesProcessed,
    this.currentFileBytes = 0,
    this.currentFileTotal = 0,
  });
}

/// Real-time transmission rate calculator: a byte increment based on slide window statistics for the most recent time,
/// Output current instantaneous rate (MB/s) to avoid when the previous "cumulative average rate" stops between files
/// Continuous decay does not reflect the actual ingestion of the current link.
///
//Use:
/// final speed = _TransferSpeedTracker(window: const Duration(seconds: 2));
/// speed.add(bytesDelta); / / Call every byte completed
/// speed.currentMBs(); / Taking current instant rate
class _TransferSpeedTracker {
  _TransferSpeedTracker({this.window = const Duration(seconds: 2)});

  final Duration window;
  /// Queue replacement List: removeFirst() is O(1) to avoid O(n) costs of removeAt(0).
  final Queue<_Sample> _samples = Queue();
  int _totalBytes = 0;
  /// Effective byte accumulation in window instead of O(n)old in currentMBs().
  int _windowBytes = 0;

  void add(int bytesDelta) {
    if (bytesDelta <= 0) return;
    final now = DateTime.now();
    _samples.addLast(_Sample(now, bytesDelta));
    _totalBytes += bytesDelta;
    _windowBytes += bytesDelta;
    _evict(now);
  }

  /// Current instant rate (MB/s). Returns 0 when no samples are found in the window.
  double currentMBs() {
    final now = DateTime.now();
    _evict(now);
    if (_windowBytes <= 0) return 0.0;
    final windowSeconds = window.inMilliseconds / 1000.0;
    if (windowSeconds <= 0) return 0.0;
    return (_windowBytes / (1024 * 1024)) / windowSeconds;
  }

  /// Accumulated transmission bytes (for the remaining bytes of ETA).
  int get totalBytes => _totalBytes;

  void _evict(DateTime now) {
    final cutoff = now.subtract(window);
    while (_samples.isNotEmpty && _samples.first.time.isBefore(cutoff)) {
      final removed = _samples.removeFirst();
      _windowBytes -= removed.bytes;
    }
  }
}

class _Sample {
  final DateTime time;
  final int bytes;
  _Sample(this.time, this.bytes);
}

// == sync, corrected by elderman ==

class _ParsedRemotePath {
  final String connectionId;
  final String remotePath;
  _ParsedRemotePath({required this.connectionId, required this.remotePath});
}

/// encryption Synchronization.
enum SyncDirection { localToRemote, remoteToLocal, bidirectional }

/// One synchronization module: Synchronize local directory [localDir] with remote target directory [remoteTargetPath].
/// [remoteTargetPath] shape like `remote://{connectionId}|{serverPath}`.
class CategorySyncPair {
  /// Local base directory (relative path baseline/ remote->local download landing directory).
  final String localDir;
  /// List of actual local file categories that need to be synchronized (only these files, not entire folders).
  final List<String> localFiles;
  /// Remote base path, shape like `remote://{connectionId}|{serverPath}`.
  final String remoteTargetPath;
  const CategorySyncPair({
    required this.localDir,
    required this.localFiles,
    required this.remoteTargetPath,
  });
}

/// Synchronize results.
class CategorySyncResult {
  /// List of local file path(s) that this sync overwrite (including skipping unchanged) (used for cloud badge refreshing).
  final List<String> syncedLocalPaths;
  final int transferredUnits;
  final int syncedCount;
  const CategorySyncResult({
    this.syncedLocalPaths = const [],
    this.transferredUnits = 0,
    this.syncedCount = 0,
  });
}
