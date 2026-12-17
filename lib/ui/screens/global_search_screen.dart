import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:path/path.dart' as p;
import '../../providers/file_manager_provider.dart';
import '../../providers/media_provider.dart';
import '../../models/file_item_model.dart';
import '../widgets/file_item.dart';
import '../widgets/folder_item.dart';
import '../widgets/file_action_dialogs.dart';
import '../widgets/batch_rename_dialog.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../services/folder_share_service.dart';
import '../widgets/directory_tab_bar.dart';
import '../../core/utils.dart';
import '../widgets/selection_action_bar.dart';
import '../widgets/feature_search_index.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'app_clone_manager_screen.dart';

class GlobalSearchScreen extends StatefulWidget {
  final String? searchFolderPath;
  const GlobalSearchScreen({super.key, this.searchFolderPath});

  @override
  State<GlobalSearchScreen> createState() => _GlobalSearchScreenState();
}

class _GlobalSearchScreenState extends State<GlobalSearchScreen> {
  final TextEditingController _searchController = TextEditingController();
  String _query = '';
  String? _selectedFilter; // All, Folders, Images, Videos, Audio, Documents
  
  List<FileItemModel> _results = [];
  bool _isSearching = false;
  StreamSubscription<void>? _searchSubscription;
  // Search anti-shake: Avoid synchronously traversing the entire media library every time you enter a character on a low-end machine, causing input lag.
  Timer? _searchDebounceTimer;

  /// Search result shard buffering (see [_queueResult]): SetState one by one will cause the result
  /// list to be rebuilt thousands of times in a full search, which is one of the main reasons for
  /// "the more files there are, the more stuck".
  final List<FileItemModel> _pendingResults = <FileItemModel>[];
  Timer? _resultFlushTimer;

  /// Search generation: Each new search is incremented, and the shard resolution of old searches is
  /// terminated by the generation.
  int _searchGeneration = 0;

  /// A "lowercase filename" snapshot of the media index (see [_ensureMediaNameIndex]).
  List<({String path, String lowerName})>? _mediaNameIndex;

  /// Cached Provider reference (assigned in initState).
  ///
  /// ⚠️`dispose()` **must** never go back to `context.read<...>()`: At this time, the Element has
  /// been defunct (`_widget == null`). If the provider cannot find the ancestor, it will evaluate
  /// `context.widget.runtimeType` and throw `ProviderNotFoundException`, and the evaluation itself
  /// will first explode into "Null check operator used on a null value" (provider 6.1.5
  /// `provider.dart:377`) - 2026-09-25 It was reported 12 times in user forensic reports.
  late final FileManagerProvider _fileManager;

  final Set<String> _selectedPaths = {};
  bool get _isSelectionMode => _selectedPaths.isNotEmpty;

  /// The function entry list (settings page/left and right drawers) is rebuilt in
  /// didChangeDependencies as the language changes.
  List<FeatureSearchEntry> _featureIndex = const <FeatureSearchEntry>[];

  /// The function entry hit by the current query (displayed before the file results).
  List<FeatureSearchEntry> _featureResults = const <FeatureSearchEntry>[];

  int get _totalSelectedSize {
    int total = 0;
    for (final path in _selectedPaths) {
      final item = _results.firstWhere(
        (e) => e.path == path,
        orElse: () => FileItemModel(
          entity: File(path),
          name: '',
          path: path,
          isDirectory: false,
          size: 0,
          modified: DateTime.now(),
        ),
      );
      total += item.size;
    }
    return total;
  }

  String? _searchFolderPath;
  String? _lastActivePath;

  List<String> get _filters => [
    L10n.of(context).ui_all,
    L10n.of(context).ui_folders,
    L10n.of(context).ui_images,
    L10n.of(context).ui_videos,
    L10n.of(context).ui_audio,
    L10n.of(context).ui_documents,
  ];

  @override
  void initState() {
    super.initState();
    final fileProvider = context.read<FileManagerProvider>();
    _fileManager = fileProvider;
    // By default, the search starts from the "current folder" (consistent with ES: opening the search in the privacy system/subfolder will search the directory),
    // Degrades to a full-device global search only when at the storage root.
    // Fix: The vivo privacy system folder cannot be found recursively from /storage/emulated/0 globally (the directory needs to be listed from the current path).
    final current = fileProvider.currentPath;
    _searchFolderPath = widget.searchFolderPath ??
        (current.isNotEmpty ? current : '/storage/emulated/0');
    _lastActivePath = fileProvider.currentPath;
    fileProvider.addListener(_onFileManagerChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Initialize the default filter to "all" (needs to be executed in didChangeDependencies because it depends on L10n)
    _selectedFilter ??= L10n.of(context).ui_all;
    // The function entry list (settings/left and right drawers) depends on L10n, which is built and cached here——
    // Pure memory matching does not require rebuilding the list for each input.
    _featureIndex = FeatureSearchIndex.build(context);
  }

  @override
  void dispose() {
    _searchDebounceTimer?.cancel();
    _resultFlushTimer?.cancel();
    _searchSubscription?.cancel();
    _searchController.dispose();
    // Unregister the listener with a cached reference: the context here has expired and can no longer be read (NPE will be thrown).
    _fileManager.removeListener(_onFileManagerChanged);
    super.dispose();
  }

  void _onFileManagerChanged() {
    if (!mounted) return;
    final fileProvider = _fileManager;
    final newPath = fileProvider.currentPath;
    if (newPath != _lastActivePath) {
      _lastActivePath = newPath;
      setState(() {
        _searchFolderPath = newPath;
      });
      _executeSearch();
    } else {
      setState(() {});
    }
  }

  void _onSearchChanged(String value) {
    final queryLower = value.trim().toLowerCase();
    setState(() {
      _query = value.trim();
      // The function entrance is pure memory matching, with immediate results and no anti-shake involved (otherwise it will flash "no result" first).
      _featureResults = queryLower.isEmpty
          ? const <FeatureSearchEntry>[]
          : _featureIndex
                .where((entry) => entry.matches(queryLower))
                .toList();
    });
    // Anti-shake: When the user continuously inputs, the search is actually performed only after a pause, to avoid traversing the entire media library for each character and causing input lag.
    _searchDebounceTimer?.cancel();
    // 280ms: The keyboard dialog animation itself is about 250ms. If the anti-shake is shorter than this, the full scan will be performed during the animation.
    // When started midway, the frames of the input method are directly squeezed out (user feedback states that "the keyboard freezes as soon as the keyboard is played").
    _searchDebounceTimer = Timer(const Duration(milliseconds: 280), _executeSearch);
  }

  void _onFilterChanged(String filter) {
    setState(() {
      _selectedFilter = filter;
    });
    _executeSearch();
  }

  void _executeSearch() {
    _searchDebounceTimer?.cancel();
    _searchSubscription?.cancel();
    _cancelResultFlush();
    _clearSelection();
    // Generation: Incremented with each new search. Results in the old search that are being parsed by shards are discarded based on generation.
    // Otherwise, when "enter a first and then ab", the result of a will appear in the list of ab.
    final gen = ++_searchGeneration;
    if (_query.isEmpty) {
      setState(() {
        _results = [];
        _isSearching = false;
      });
      return;
    }

    setState(() {
      _results = [];
      _isSearching = true;
    });

    final Set<String> seenPaths = {};
    final List<FileItemModel> currentBatch = [];
    final mediaProvider = context.read<MediaProvider>();
    final fileProvider = context.read<FileManagerProvider>();

    final qLower = _query.toLowerCase();
    final l10n = L10n.of(context);
    final allFilter = _selectedFilter == l10n.ui_all;
    final docFilter = _selectedFilter == l10n.ui_documents;

    final isGlobal = _searchFolderPath == null ||
        _searchFolderPath == '/storage/emulated/0' ||
        _searchFolderPath == '/';

    final rootPath = isGlobal
        ? (Platform.isAndroid ? '/storage/emulated/0' : fileProvider.currentPath)
        : _searchFolderPath!;

    // 1) Media index (pure memory) matching.
    //
    // ⚠️ Here is the first hot spot of "typing lag": the old implementation reads the entire index one by one
    // `p.basename()` (internal split out the entire path segment) + `toLowerCase()`, large storage
    // The index on the device can reach tens of thousands, and every word typed must be recalculated. Instead, cache it in a copy of
    // Do pure contains on the lowercase file name snapshot**, and rebuild it only when the index itself changes (length changes).
    if (allFilter || docFilter) {
      // ⚠️ Only fetch once: `documents` is the getter of **re-filtering + creating a new list every time**
      // (Noise filtering/excluding directories/custom directories are judged one by one). Written in the loop condition it will become
      // O(n²) - When there are tens of thousands of indexes, one search can hold down the interface for several seconds.
      final docs = mediaProvider.documents;
      final nameIndex = _ensureMediaNameIndex(docs);
      final matchedDocs = <FileSystemEntity>[];
      for (var i = 0; i < nameIndex.length; i++) {
        final e = nameIndex[i];
        if (!e.lowerName.contains(qLower)) continue;
        if (!isGlobal && !e.path.startsWith(rootPath)) continue;
        if (!seenPaths.add(e.path)) continue;
        matchedDocs.add(docs[i]);
      }
      // Hit item **Shard** parsing (40 per shard, give way to event loop between shards).
      // The old implementation uses `Future.wait` to give all hits at once stat: Losing an "a" may simultaneously
      // Throwing tens of thousands of stat, IO is saturated together with the main isolate - the keyboard animation naturally drops frames.
      if (matchedDocs.isNotEmpty) {
        unawaited(_resolveDocsInChunks(matchedDocs, gen));
      }
    }

    if (allFilter || _selectedFilter == l10n.ui_audio) {
      for (final song in mediaProvider.audios) {
        final path = song.data;
        if (!isGlobal && !path.startsWith(rootPath)) continue;
        final name = p.basename(path);
        if (!seenPaths.add(path)) continue;
        if (!name.toLowerCase().contains(qLower)) continue;
        currentBatch.add(FileItemModel(
          entity: File(path),
          name: song.title,
          path: path,
          isDirectory: false,
          size: song.size,
          modified: DateTime.fromMillisecondsSinceEpoch((song.dateModified ?? 0) * 1000),
        ));
      }
    }

    // Update state instantly with cached media results
    if (currentBatch.isNotEmpty) {
      setState(() {
        _results = List.from(currentBatch);
      });
    }

    // 2. Customize recursive search, skip unprivileged directories and continue searching other directories
    _searchSubscription = _recursiveSearch(
      rootPath: rootPath,
      qLower: qLower,
      isGlobal: isGlobal,
      rootPathFilter: rootPath,
      seenPaths: seenPaths,
      onResult: _queueResult,
      onDone: () {
        if (mounted) {
          // At the end, the remaining results in the buffer are flushed out immediately, without waiting for the 90ms throttling window.
          _flushResults();
          setState(() {
            _isSearching = false;
          });
        }
      },
      onError: (e) {
        debugPrint('Error while searching file system: $e');
      },
    );
  }

  /// A "lowercase filename" snapshot of the media index to avoid basename/lowering the entire index
  /// every time a key is pressed.
  ///
  /// The failure criterion only looks at the length: changes in the media list (refreshing/scanning
  /// new files in the background) are almost certainly accompanied by changes in the quantity; even
  /// if the quantity happens to be unchanged at a certain time, at worst it will only display a few
  /// fewer index results, and the recursive search will still fill it in - it is not worth using
  /// the complete content comparison to exchange for this accuracy (that is O(n) and requires
  /// allocation).
  List<({String path, String lowerName})> _ensureMediaNameIndex(
    List<FileSystemEntity> docs,
  ) {
    final cached = _mediaNameIndex;
    if (cached != null && cached.length == docs.length) return cached;
    final built = List<({String path, String lowerName})>.generate(
      docs.length,
      (i) {
        final path = docs[i].path;
        // Only take the last segment to avoid splitting the entire path inside p.basename.
        final slash = path.lastIndexOf('/');
        final name = slash < 0 ? path : path.substring(slash + 1);
        return (path: path, lowerName: name.toLowerCase());
      },
      growable: false,
    );
    _mediaNameIndex = built;
    return built;
  }

  /// Slice parsed media index hits (40 per slice, one beat allowed between slices).
  ///
  /// Upper limit of 400: Continuing stat when there are thousands of hits only fills up the IO, and
  /// the user cannot scroll that far. The subsequent results are left to recursive search to fill
  /// in as needed.
  Future<void> _resolveDocsInChunks(List<FileSystemEntity> docs, int gen) async {
    const int chunkSize = 40;
    const int maxResolve = 400;
    final total = math.min(docs.length, maxResolve);
    for (var start = 0; start < total; start += chunkSize) {
      if (!mounted || gen != _searchGeneration) return;
      final end = math.min(start + chunkSize, total);
      for (var i = start; i < end; i++) {
        try {
          final item = await FileItemModel.fromEntityAsync(docs[i]);
          if (!mounted || gen != _searchGeneration) return;
          _queueResult(item);
        } catch (_) {}
      }
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// Results are backfilled in batches.
  ///
  /// The old implementation hits `setState` once for each hit: a full search can easily hit
  /// thousands of hits ⇒ As a result, the list is rebuilt thousands of times, and the entire
  /// `build` (including AppBar's `DirectoryTabBar`, filter bar, and empty status judgment) must be
  /// rerun each time. This is the second hot spot of "the more files you have, the more stuck you
  /// get". Change to advanced buffer, flushing at most every 90ms.
  void _queueResult(FileItemModel item) {
    _pendingResults.add(item);
    _resultFlushTimer ??= Timer(
      const Duration(milliseconds: 90),
      _flushResults,
    );
  }

  void _flushResults() {
    // Only the timer is cleared, not the buffer - the buffer is being flushed into the list next.
    _resultFlushTimer?.cancel();
    _resultFlushTimer = null;
    if (!mounted || _pendingResults.isEmpty) return;
    final batch = List<FileItemModel>.of(_pendingResults);
    _pendingResults.clear();
    setState(() {
      _results.addAll(batch);
    });
  }

  void _cancelResultFlush() {
    _resultFlushTimer?.cancel();
    _resultFlushTimer = null;
    _pendingResults.clear();
  }

  /// Customize recursive search, skip unprivileged directories and continue searching other
  /// directories
  ///
  /// Concurrency upper limit [maxConcurrentDirs]: The old implementation has no throttling at all -
  /// every time a directory is entered, `activeTasks++` is sent and 6 more are sent immediately.
  /// The full search will instantly pull up hundreds or thousands of `dir.list()`, and the IO queue
  /// is saturated with the main isolate. The symptom is "stuttering while typing, and jamming even
  /// when the keyboard is put away." The more files there are, the worse the problem becomes.
  StreamSubscription<void> _recursiveSearch({
    required String rootPath,
    required String qLower,
    required bool isGlobal,
    required String rootPathFilter,
    required Set<String> seenPaths,
    required void Function(FileItemModel) onResult,
    required VoidCallback onDone,
    required void Function(dynamic) onError,
  }) {
    var isCancelled = false;
    var running = 0;
    var closed = false;
    const int maxConcurrentDirs = 6;
    final pendingDirs = <String>[];

    // ⚠️ Cancellation must fall into the recursion itself. The old implementation did not have `onCancel`: when the search term changed it just changed the subscription
    // Throw it away, the old recursion is still running, and setState is still filling the old results into the list ⇒ Each time a key is pressed, more
    // If you traverse the whole thing in one line, the more you lose, the more stuck you get, and the results will be inconsistent.
    final controller = StreamController<void>(
      onCancel: () {
        isCancelled = true;
        pendingDirs.clear();
      },
    );

    void closeIfIdle() {
      if (closed || isCancelled) return;
      if (running == 0 && pendingDirs.isEmpty) {
        closed = true;
        controller.close();
      }
    }

    Future<void> scanDirectory(String dirPath) async {
      // First, take out the objects that depend on context: as soon as you enter enumerate, you will cross the asynchronous boundary.
      // Touching context later will trigger use_build_context_synchronously (and there is a real risk of failure).
      final fileProvider = context.read<FileManagerProvider>();
      final l10n = L10n.of(context);
      final currentFilter = _selectedFilter;
      try {
        // Restricted paths (Android/data, Android/obb of other applications) cannot go through Dart IO in-line.
        // Multi-channel enumeration that is uniformly handed over to the provider (shell → standard path → deformed path → underlying path).
        List<(String path, bool isDir, FileItemModel? prebuilt)> entries;

        if (fileProvider.isRestrictedPath(dirPath)) {
          // Restricted directory (Android/{data,obb} for other applications): use multi-channel enumeration of provider.
          // The old implementation requires root/Shizuku to be available, otherwise **the entire directory is skipped** ——
          // In the "direct access without authorization" mode, the global search results in Android/data are always empty (feedback from real devices).
          final items = await fileProvider.listRestrictedChildItems(
            dirPath,
            showHidden: fileProvider.showHiddenFiles,
          );
          entries = [for (final it in items) (it.path, it.isDirectory, it)];
        } else {
          final dir = Directory(dirPath);
          if (!await dir.exists()) return;
          final entities = await dir.list(followLinks: false).toList();
          entries = [for (final e in entities) (e.path, e is Directory, null)];
        }
        if (isCancelled) return;

        for (final (path, isDir, prebuilt) in entries) {
          if (isCancelled) return;
          final name = p.basename(path);

          // Check if the file name matches the search term
          if (name.toLowerCase().contains(qLower)) {
            bool matchFilter = false;
            if (currentFilter == l10n.ui_all) {
              matchFilter = true;
            } else if (currentFilter == l10n.ui_folders && isDir) {
              matchFilter = true;
            } else if (currentFilter == l10n.ui_images && !isDir && _isImage(name)) {
              matchFilter = true;
            } else if (currentFilter == l10n.ui_videos && !isDir && _isVideo(name)) {
              matchFilter = true;
            } else if (currentFilter == l10n.ui_audio && !isDir && _isAudio(name)) {
              matchFilter = true;
            } else if (currentFilter == l10n.ui_documents && !isDir && _isDoc(name)) {
              matchFilter = true;
            }

            if (matchFilter && !seenPaths.contains(path)) {
              seenPaths.add(path);
              try {
                // Restricted entries are constructed during the enumeration phase (Dart IO stat can no longer be used);
                // Normal entries maintain a lazy stat and only parse metadata when the search term is hit.
                final item = prebuilt ??
                    await FileItemModel.fromEntityAsync(
                      isDir ? Directory(path) : File(path),
                    );
                if (!isCancelled) {
                  onResult(item);
                }
              } catch (e) {
                debugPrint('Error parsing file $path: $e');
              }
            }
          }

          // Directories are enqueued and expanded one by one according to the concurrency upper limit by [pump] (do not recurse directly here).
          if (isDir) pendingDirs.add(path);
        }
      } catch (e) {
        if (!isCancelled) {
          debugPrint('Error while searching directory $dirPath: $e');
          onError(e);
        }
      }
    }

    void pump() {
      if (isCancelled) return;
      while (running < maxConcurrentDirs && pendingDirs.isNotEmpty) {
        final dirPath = pendingDirs.removeAt(0);
        running++;
        // Use try/finally to ensure that running will be recycled: if you miss it once, it will never be closed again.
        // The interface will always stop at "Searching".
        unawaited(() async {
          try {
            await scanDirectory(dirPath);
          } catch (_) {
          } finally {
            running--;
          }
          if (isCancelled) return;
          pump();
          closeIfIdle();
        }());
      }
      closeIfIdle();
    }

    pendingDirs.add(rootPath);
    pump();

    return controller.stream.listen(
      (_) {},
      onDone: () {
        if (!isCancelled) {
          onDone();
        }
      },
      onError: onError,
    );
  }

  // The following four types of judgments are uniformly processed FileUtils.effectiveExtensionWithDot:
  // It will ignore the sequence-number suffix (`a.jpg.1` → `.jpg`) appended by IM (QQ/WeChat),
  // Otherwise, files transferred by IM will be classified as "Other" in the search results.

  bool _isImage(String name) {
    final ext = FileUtils.effectiveExtensionWithDot(name);
    return ['.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp', '.heic', '.avif'].contains(ext);
  }

  bool _isVideo(String name) {
    final ext = FileUtils.effectiveExtensionWithDot(name);
    return ['.mp4', '.mkv', '.avi', '.mov', '.wmv', '.flv', '.webm', '.ts'].contains(ext);
  }

  bool _isAudio(String name) {
    final ext = FileUtils.effectiveExtensionWithDot(name);
    return ['.mp3', '.m4a', '.wav', '.flac', '.aac', '.ogg', '.opus', '.amr'].contains(ext);
  }

  bool _isDoc(String name) {
    final ext = FileUtils.effectiveExtensionWithDot(name);
    return ['.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx', '.txt', '.csv'].contains(ext);
  }

  // --- Multi-Selection logic ---
  void _toggleSelection(String path) {
    setState(() {
      if (_selectedPaths.contains(path)) {
        _selectedPaths.remove(path);
      } else {
        _selectedPaths.add(path);
      }
    });
  }

  void _selectAll() {
    setState(() {
      for (final item in _results) {
        _selectedPaths.add(item.path);
      }
    });
  }

  void _clearSelection() {
    setState(() {
      _selectedPaths.clear();
    });
  }

  void _handleCopySelected() {
    if (_selectedPaths.isEmpty) return;
    context.read<FileManagerProvider>().setClipboard(_selectedPaths.toList(), isCut: false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(L10n.of(context).ui_copied_n_items(_selectedPaths.length))),
    );
    _clearSelection();
  }

  void _handleCutSelected() {
    if (_selectedPaths.isEmpty) return;
    context.read<FileManagerProvider>().setClipboard(_selectedPaths.toList(), isCut: true);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(L10n.of(context).ui_cut_n_items(_selectedPaths.length))),
    );
    _clearSelection();
  }

  Future<void> _handleShareSelected() async {
    if (_selectedPaths.isEmpty) return;
    await FolderShareService.sharePaths(context, _selectedPaths.toList());
    _clearSelection();
  }

  Future<void> _handleRenameSelected() async {
    if (_selectedPaths.isEmpty) return;
    final provider = context.read<FileManagerProvider>();
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.55),
      builder: (context) => BatchRenameDialog(
        provider: provider,
        selectedPaths: _selectedPaths.toList(),
      ),
    );
    _clearSelection();
    _executeSearch();
  }

  Future<void> _handleDeleteSelected() async {
    if (_selectedPaths.isEmpty) return;
    final (confirm, toTrash) = await FileActionDialogs.showDeleteConfirmDialog(
      context,
      content: L10n.of(context).count1(_selectedPaths.length),
      items: FileActionDialogs.itemsFromPaths(_selectedPaths),
    );

    if (confirm) {
      final provider = context.read<FileManagerProvider>();
      final toDelete = _selectedPaths.toList();
      try {
        for (final path in toDelete) {
          await provider.deleteFile(path, toTrash: toTrash);
          setState(() {
            _results.removeWhere((e) => e.path == path);
          });
        }
        _clearSelection();
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(L10n.of(context).msg45326802)));
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(L10n.of(context).e17(e))));
        }
      }
    }
  }

  void _handleAction(BuildContext context, String action, String path) async {
    final provider = context.read<FileManagerProvider>();
    switch (action) {
      case 'show_in_location':
        // Use the same navigation pattern as "View Remote Cache Directory" to ensure that from any page
        // Can correctly switch to browse Tab and locate files
        provider.setNavigateToBrowseTab(true);
        Navigator.of(context).popUntil((route) => route.isFirst);
        scheduleMicrotask(() {
          provider.showFileInLocation(path);
        });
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
      case 'open_with':
        provider.showOpenWithSheet(context, path);
        break;
      case 'share':
        final isMulti = _selectedPaths.isNotEmpty && _selectedPaths.contains(path);
        final paths = isMulti ? _selectedPaths.toList() : [path];
        await FolderShareService.sharePaths(context, paths);
        if (isMulti) {
          _clearSelection();
        }
        break;
      case 'copy':
        provider.copyFile(path);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(L10n.of(context).msg4fb42e6e)));
        break;
      case 'cut':
        provider.cutFile(path);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(L10n.of(context).msge5212c58)));
        break;
      case 'rename':
        final isMulti = _selectedPaths.isNotEmpty && _selectedPaths.contains(path);
        if (isMulti && _selectedPaths.length > 1) {
          await showDialog<void>(
            context: context,
            barrierColor: Colors.black.withValues(alpha: 0.55),
            builder: (context) => BatchRenameDialog(
              provider: provider,
              selectedPaths: _selectedPaths.toList(),
            ),
          );
          _clearSelection();
          _executeSearch();
        } else {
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
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(L10n.of(context).e25(e))));
              }
              return;
            }
            if (isMulti) {
              _clearSelection();
            }
            _executeSearch(); // refresh
          }
        }
        break;
      case 'delete':
        final isMulti = _selectedPaths.isNotEmpty && _selectedPaths.contains(path);
        final (confirm, toTrash) = await FileActionDialogs.showDeleteConfirmDialog(
          context,
          content: isMulti
              ? L10n.of(context).count1(_selectedPaths.length)
              : L10n.of(context).msgee14ee27,
          items: FileActionDialogs.itemsFromPaths(
            isMulti ? _selectedPaths : [path],
          ),
        );
        if (confirm) {
          try {
            if (isMulti) {
              final toDelete = _selectedPaths.toList();
              for (final p in toDelete) {
                await provider.deleteFile(p, toTrash: toTrash);
                setState(() {
                  _results.removeWhere((e) => e.path == p);
                });
              }
              _clearSelection();
            } else {
              await provider.deleteFile(path, toTrash: toTrash);
              setState(() {
                _results.removeWhere((e) => e.path == path);
              });
            }
          } catch (e) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(L10n.of(context).e17(e))));
            }
          }
        }
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fileProvider = context.read<FileManagerProvider>();
    final isGlobal = _searchFolderPath == null ||
                     _searchFolderPath == '/storage/emulated/0' ||
                     _searchFolderPath == '/';

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppBar(
        elevation: 0,
        backgroundColor: theme.colorScheme.surface,
        leading: _isSelectionMode
            ? IconButton(
                icon: const Icon(Broken.close_square),
                onPressed: _clearSelection,
              )
            : IconButton(
                icon: const Icon(Broken.arrow_left),
                onPressed: () => Navigator.pop(context),
              ),
        title: _isSelectionMode
            ? Text(
                L10n.of(context).ui_n_selected(_selectedPaths.length, FileUtils.formatBytes(_totalSelectedSize, 1)),
                style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
              )
            : TextField(
                controller: _searchController,
                autofocus: true,
                onChanged: _onSearchChanged,
                style: theme.textTheme.titleMedium,
                decoration: InputDecoration(
                  hintText: isGlobal ? L10n.of(context).ui_global_search : L10n.of(context).msgf2ef53c0,
                  hintStyle: TextStyle(color: theme.colorScheme.onSurface.withAlpha(102)),
                  border: InputBorder.none,
                  suffixIcon: _query.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Broken.close_square, size: 20),
                          onPressed: () {
                            _searchController.clear();
                            _onSearchChanged('');
                          },
                        )
                      : null,
                ),
              ),
        bottom: (_isSelectionMode || !fileProvider.enableMultipleTabs)
            ? null
            : DirectoryTabBar(provider: fileProvider),
        actions: _isSelectionMode
            ? [
                IconButton(
                  icon: const Icon(Broken.document_copy),
                  tooltip: L10n.of(context).ui_copy_tooltip,
                  onPressed: _handleCopySelected,
                ),
                IconButton(
                  icon: const Icon(Broken.scissor),
                  tooltip: L10n.of(context).ui_cut_tooltip,
                  onPressed: _handleCutSelected,
                ),
                IconButton(
                  icon: const Icon(Broken.edit),
                  tooltip: L10n.of(context).msgc8ce4b36,
                  onPressed: _handleRenameSelected,
                ),
                IconButton(
                  icon: const Icon(Broken.trash, color: Colors.red),
                  tooltip: L10n.of(context).ui_delete_tooltip,
                  onPressed: _handleDeleteSelected,
                ),
                PopupMenuButton<String>(
                  icon: const Icon(Broken.more),
                  tooltip: L10n.of(context).msgfff96ede,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  position: PopupMenuPosition.under,
                  elevation: 8,
                  onSelected: (action) {
                    if (action == 'select_all') {
                      _selectAll();
                    } else if (action == 'share') {
                      _handleShareSelected();
                    } else if (action == 'properties') {
                      showDialog(
                        context: context,
                        builder: (context) => PropertiesModalDialog(
                          selectedPaths: _selectedPaths.toList(),
                          provider: fileProvider,
                        ),
                      );
                    }
                  },
                  itemBuilder: (context) => [
                    PopupMenuItem<String>(
                      value: 'select_all',
                      child: Row(
                        children: [
                          const Icon(Broken.tick_square, size: 20),
                          const SizedBox(width: 12),
                          Text(L10n.of(context).ui_select_all, style: const TextStyle(fontWeight: FontWeight.w500)),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'share',
                      child: Row(
                        children: [
                          const Icon(Icons.share_outlined, size: 20),
                          const SizedBox(width: 12),
                          Text(L10n.of(context).ui_share, style: const TextStyle(fontWeight: FontWeight.w500)),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'properties',
                      child: Row(
                        children: [
                          const Icon(Broken.info_circle, size: 20),
                          const SizedBox(width: 12),
                          Text(L10n.of(context).ui_properties, style: const TextStyle(fontWeight: FontWeight.w500)),
                        ],
                      ),
                    ),
                  ],
                ),
              ]
            : null,
      ),
      body: GestureDetector(
        onHorizontalDragEnd: (details) {
          final fileProvider = context.read<FileManagerProvider>();
          if (!fileProvider.enableMultipleTabs || fileProvider.enableSplitScreen || _isSelectionMode) {
            return;
          }
          final velocity = details.primaryVelocity ?? 0.0;
          // Swipe Left (moves right-to-left) -> Next Tab
          if (velocity < -300) {
            if (fileProvider.activeTabIndex < fileProvider.tabs.length - 1) {
              fileProvider.setActiveTab(fileProvider.activeTabIndex + 1);
            } else if (fileProvider.activeTabIndex == fileProvider.tabs.length - 1) {
              fileProvider.addTab(fileProvider.rootPath);
            }
          }
          // Swipe Right (moves left-to-right) -> Previous Tab
          else if (velocity > 300) {
            if (fileProvider.activeTabIndex > 0) {
              fileProvider.setActiveTab(fileProvider.activeTabIndex - 1);
            }
          }
        },
        behavior: HitTestBehavior.translucent,
        child: Column(
        children: [
          // Filter Chips Row (Z3nF113 style)
          Container(
            height: 56,
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: _filters.length,
              itemBuilder: (context, index) {
                final filter = _filters[index];
                final isSelected = filter == _selectedFilter;
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: InkWell(
                    onTap: () => _onFilterChanged(filter),
                    borderRadius: BorderRadius.circular(16),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      decoration: BoxDecoration(
                        color: isSelected
                            ? theme.colorScheme.primary.withAlpha(38)
                            : theme.colorScheme.surface,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: isSelected
                              ? theme.colorScheme.primary
                              : theme.dividerColor.withAlpha(51),
                          width: 1.5,
                        ),
                      ),
                      child: Row(
                        children: [
                          if (isSelected) ...[
                            Icon(Broken.tick_circle, size: 16, color: theme.colorScheme.primary),
                            const SizedBox(width: 6),
                          ],
                          Text(
                            filter,
                            style: TextStyle(
                              fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                              color: isSelected
                                  ? theme.colorScheme.primary
                                  : theme.colorScheme.onSurface.withAlpha(178),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          
          // Search Progress Indicator
          if (_isSearching)
            LinearProgressIndicator(
              backgroundColor: theme.colorScheme.primary.withAlpha(25),
              color: theme.colorScheme.primary,
              minHeight: 2,
            )
          else
            const SizedBox(height: 2),
 
          // Results List / Empty State
          Expanded(
            child: _query.isEmpty
                ? _buildEmptyState(
                    theme,
                    Broken.search_normal_1,
                    isGlobal ? L10n.of(context).msg88e45bb8 : L10n.of(context).ui_search_this_folder,
                    isGlobal
                        ? L10n.of(context).ui_global_search_hint
                        : L10n.of(context).ui_search_files_subfolders_in(_searchFolderPath!.split("/").last),
                  )
                : _results.isEmpty && !_isSearching && _featureResults.isEmpty
                    ? _buildNoResultView(theme)
                    : _buildResultList(theme),
          ),
        ],
      ),
    ),
  );
}

  /// View when the file has no results.
  ///
  /// The "Search in Settings" entry is still given - the setting items are not search indexed
  /// (hundreds of switches), and whether there is a match is determined by the setting page's own
  /// filtering logic, so we cannot conclude "no results" for it here.
  Widget _buildNoResultView(ThemeData theme) {
    final l10n = L10n.of(context);
    return Column(
      children: [
        _buildFeatureTile(
          theme,
          icon: Broken.setting_2,
          title: l10n.ui_search_in_settings,
          subtitle: '\u201C$_query\u201D',
          onTap: _openSettingsSearch,
        ),
        Divider(height: 1, color: theme.dividerColor.withAlpha(51)),
        Expanded(
          child: _buildEmptyState(
            theme,
            Broken.document_filter,
            l10n.ui_no_results,
            l10n.ui_no_match_for(_query),
          ),
        ),
      ],
    );
  }

  /// Search result list: The function entrance (Settings/Left and Right Drawers) is grouped in the
  /// front, and the file results are in the back.
  Widget _buildResultList(ThemeData theme) {
    // Hide the function entrance in multi-select mode to avoid confusion with file batch operations.
    final featureTiles = _isSelectionMode
        ? const <Widget>[]
        : _buildFeatureTiles(theme);
    return ListView.builder(
      physics: const BouncingScrollPhysics(),
      itemCount: featureTiles.length + _results.length,
      itemBuilder: (context, index) {
        if (index < featureTiles.length) {
          return featureTiles[index];
        }
        final item = _results[index - featureTiles.length];
        final isItemSelected = _selectedPaths.contains(item.path);

        if (item.isDirectory) {
          return FolderItem(
            folder: item,
            isSelected: isItemSelected,
            showShowInLocationOption: true,
            onTap: () {
              if (_isSelectionMode) {
                _toggleSelection(item.path);
              } else {
                // Use the same navigation pattern as "View Remote Cache Directory":
                // Set the path to navigate and switch to Browse Tab to ensure that from any page
                // (Drawer, category page, etc.) After opening the search, you can jump to the browsing page correctly.
                final provider = context.read<FileManagerProvider>();
                provider.setPendingBrowseNavigation(item.path, []);
                provider.setNavigateToBrowseTab(true);
                Navigator.of(context).popUntil((route) => route.isFirst);
              }
            },
            onLongPress: () => _toggleSelection(item.path),
            onAction: (action) => _handleAction(context, action, item.path),
          );
        } else {
          return FileItem(
            file: item,
            isSelected: isItemSelected,
            showShowInLocationOption: true,
            onTap: () {
              if (_isSelectionMode) {
                _toggleSelection(item.path);
              } else {
                context.read<FileManagerProvider>().openFile(context, item.path);
              }
            },
            onLongPress: () => _toggleSelection(item.path),
            onAction: (action) => _handleAction(context, action, item.path),
          );
        }
      },
    );
  }

  /// Function entry result: group title + entry.
  ///
  /// The first fix is "Search for <query term> in settings" - handing the query term directly to
  /// the settings page's own filtering logic, thereby covering all second-level page entries on the
  /// settings page (no need to maintain an index for hundreds of switches).
  List<Widget> _buildFeatureTiles(ThemeData theme) {
    if (_query.isEmpty) return const <Widget>[];
    final l10n = L10n.of(context);
    final widgets = <Widget>[];

    widgets.add(_buildFeatureSectionHeader(theme, l10n.cat_settings));
    widgets.add(
      _buildFeatureTile(
        theme,
        icon: Broken.setting_2,
        title: l10n.ui_search_in_settings,
        subtitle: '“$_query”',
        onTap: _openSettingsSearch,
      ),
    );

    for (final group in FeatureSearchGroup.values) {
      final items =
          _featureResults.where((entry) => entry.group == group).toList();
      if (items.isEmpty) continue;
      widgets.add(
        _buildFeatureSectionHeader(
          theme,
          FeatureSearchIndex.groupTitle(l10n, group),
        ),
      );
      for (final entry in items) {
        widgets.add(
          _buildFeatureTile(
            theme,
            icon: entry.icon,
            title: entry.title,
            subtitle: entry.subtitle,
            onTap: () {
              // First close the search page and return to the homepage, and then the entry itself opens the target page/triggers the action.
              final navigator = Navigator.of(context);
              entry.onOpen(context, navigator);
            },
          ),
        );
      }
    }
    return widgets;
  }

  /// Submit the current query term to the settings page for filtering (switch to the settings tab
  /// and enter the search mode).
  void _openSettingsSearch() {
    final provider = context.read<FileManagerProvider>();
    Navigator.of(context).popUntil((route) => route.isFirst);
    provider.requestSettingsSearch(_query);
  }

  Widget _buildFeatureSectionHeader(ThemeData theme, String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w700,
          color: theme.colorScheme.primary,
          letterSpacing: 0.4,
        ),
      ),
    );
  }

  Widget _buildFeatureTile(
    ThemeData theme, {
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: theme.colorScheme.primary.withAlpha(25),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, size: 20, color: theme.colorScheme.primary),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (subtitle.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: theme.colorScheme.onSurface.withAlpha(128),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Icon(
              Broken.arrow_right_3,
              size: 16,
              color: theme.colorScheme.onSurface.withAlpha(90),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState(ThemeData theme, IconData icon, String title, String subtitle) {
    return Center(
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
              child: Icon(icon, size: 64, color: theme.colorScheme.primary),
            ),
            const SizedBox(height: 24),
            Text(
              title,
              style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: TextStyle(color: theme.colorScheme.onSurface.withAlpha(127), fontSize: 15),
            ),
          ],
        ),
      ),
    );
  }
}
