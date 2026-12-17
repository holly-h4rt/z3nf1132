import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import '../../core/icon_fonts/broken_icons.dart';
import '../../core/utils.dart';
import '../../core/file_name_validation.dart';
import '../../models/file_item_model.dart';
import 'package:provider/provider.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/root_shizuku_service.dart';
import '../widgets/file_action_dialogs.dart';
import '../widgets/file_item.dart';
import '../widgets/folder_item.dart';
import '../widgets/file_grid_item.dart';
import '../widgets/folder_grid_item.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

class InternalFilePickerScreen extends StatefulWidget {
  final String rootPath;
  final bool pickDirectory;
  final String? initialPath;

  const InternalFilePickerScreen({super.key, required this.rootPath, this.pickDirectory = false, this.initialPath});

  static Future<List<String>?> show(BuildContext context, {required String rootPath, bool pickDirectory = false, String? initialPath}) {
    return Navigator.push<List<String>>(
      context,
      MaterialPageRoute(builder: (_) => InternalFilePickerScreen(rootPath: rootPath, pickDirectory: pickDirectory, initialPath: initialPath)),
    );
  }

  @override
  State<InternalFilePickerScreen> createState() => _InternalFilePickerScreenState();
}

class _InternalFilePickerScreenState extends State<InternalFilePickerScreen> {
  /// Starting directory: Android internal storage.
  ///
  /// When called by a third-party app, the initialization link on the home page will not be
  /// followed (`provider.init()` will be called in `DirectoryScreen.initState`). At this time,
  /// `provider.rootPath` is still an empty string. ⇒ Using it directly as the starting directory
  /// will open a "folder is empty" page. The user must click the drive selector in the upper right
  /// corner to switch to internal storage to use it. So here’s the bottom line: when the starting
  /// directory is unavailable, it will fall to internal storage.
  static const String _internalStoragePath = '/storage/emulated/0';

  late String _activeRootPath;
  late String _currentPath;
  bool _isLoading = true;
  List<FileItemModel> _items = [];
  final Set<String> _selectedPaths = {};
  final Map<String, double> _scrollOffsets = {};
  final ScrollController _scrollController = ScrollController();

  static bool _isUsableDir(String? path) =>
      path != null && path.isNotEmpty && Directory(path).existsSync();

  /// Selector's starting directory: `initialPath` → `rootPath` → Internal storage volume → Internal
  /// storage constant. If any string is an empty string or the directory no longer exists, the user
  /// will go down. The user will never stop at "The folder is empty".
  String _resolveStartPath(FileManagerProvider provider) {
    if (_isUsableDir(widget.initialPath)) return widget.initialPath!;
    if (_isUsableDir(widget.rootPath)) return widget.rootPath;
    for (final vol in provider.storageVolumes) {
      if (vol.isInternal && _isUsableDir(vol.path)) return vol.path;
    }
    if (_isUsableDir(_internalStoragePath)) return _internalStoragePath;
    // Extreme case (volumes are not enumerated): keep the original value, and _loadDirectory will show an empty state.
    return widget.initialPath ?? widget.rootPath;
  }

  @override
  void initState() {
    super.initState();
    final start = _resolveStartPath(context.read<FileManagerProvider>());
    _activeRootPath = start;
    _currentPath = start;
    _scrollController.addListener(() {
      _scrollOffsets[_currentPath] = _scrollController.offset;
    });
    _loadDirectory(_currentPath);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _loadDirectory(String path) async {
    setState(() => _isLoading = true);

    try {
      final provider = context.read<FileManagerProvider>();
      final isRestricted = provider.isRestrictedPath(path);

      if (isRestricted) {
        final items = await RootShizukuService.listFiles(
          path,
          useRoot: provider.useRootMode,
          showHiddenFiles: provider.showHiddenFiles,
        );

        final folders = <FileItemModel>[];
        final files = <FileItemModel>[];

        for (var item in items) {
          if (item.isDirectory) {
            folders.add(item);
          } else if (!widget.pickDirectory) {
            files.add(item);
          }
        }

        folders.sort((a, b) => FileUtils.compareNatural(a.name, b.name));
        files.sort((a, b) => FileUtils.compareNatural(a.name, b.name));

        if (mounted) {
          setState(() {
            _currentPath = path;
            _items = [...folders, ...files];
            _isLoading = false;
          });

          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (_scrollController.hasClients) {
              final offset = _scrollOffsets[_currentPath] ?? 0.0;
              _scrollController.jumpTo(offset);
            }
          });
        }
        return;
      }

      final dir = Directory(path);
      if (await dir.exists()) {
        _currentPath = path;
        final entities = await dir.list().toList();

        final folders = <FileItemModel>[];
        final files = <FileItemModel>[];

        // Run stat in batches (200 per batch, give up the event loop between batches) to avoid one-time concurrency in large directories
        // stat's IO callback floods the event loop and causes UI lag.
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

        for (var item in items) {
          try {
            if (item.isDirectory) {
              folders.add(item);
            } else if (!widget.pickDirectory) {
              files.add(item);
            }
          } catch (_) {}
        }

        folders.sort((a, b) => FileUtils.compareNatural(a.name, b.name));
        files.sort((a, b) => FileUtils.compareNatural(a.name, b.name));

        if (mounted) {
          setState(() {
            _items = [...folders, ...files];
            _isLoading = false;
          });

          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (_scrollController.hasClients) {
              final offset = _scrollOffsets[_currentPath] ?? 0.0;
              _scrollController.jumpTo(offset);
            }
          });
        }
        return;
      }
    } catch (e) {
      debugPrint('Error loading directory: $e');
    }

    if (mounted) {
      setState(() => _isLoading = false);
    }
  }

  Future<bool> _goBack() async {
    if (_currentPath == _activeRootPath || _currentPath == '/' || p.dirname(_currentPath) == _currentPath) {
      return false;
    }
    final parent = p.dirname(_currentPath);
    await _loadDirectory(parent);
    return true;
  }

  Future<void> _createFolder() async {
    final newFolderName = await FileActionDialogs.showTextInputDialog(
      context,
      title: L10n.of(context).msgf3a485df,
      hint: L10n.of(context).msgfba1f416,
      actionText: L10n.of(context).ui_create,
    );
    if (newFolderName != null && newFolderName.isNotEmpty) {
      // Legality of the name: When it contains delimiters such as '/', p.join will spell out the nested path.
      // Directory.create() will create the intermediate directory together.
      final problem = validateFileName(newFolderName);
      if (problem != null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(fileNameProblemText(L10n.of(context), problem)),
              backgroundColor: Colors.redAccent,
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
        return;
      }
      setState(() => _isLoading = true);
      try {
        final provider = context.read<FileManagerProvider>();
        final isRestricted = provider.isRestrictedPath(_currentPath);
        final targetPath = p.join(_currentPath, newFolderName);

        if (isRestricted) {
          await RootShizukuService.createFolder(
            _currentPath,
            newFolderName,
            useRoot: provider.useRootMode
          );
        } else {
          await Directory(targetPath).create();
        }

        await _loadDirectory(_currentPath);
      } catch (e) {
        debugPrint('Error creating folder in picker: $e');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).e3(e))),
          );
        }
      } finally {
        if (mounted) {
          setState(() => _isLoading = false);
        }
      }
    }
  }

  void _toggleSelect(String path) {
    setState(() {
      if (_selectedPaths.contains(path)) {
        _selectedPaths.remove(path);
      } else {
        _selectedPaths.add(path);
      }
    });
  }

  void _showStorageVolumeModal(BuildContext context) {
    try {
      HapticFeedback.mediumImpact();
    } catch (_) {}

    final theme = Theme.of(context);
    final provider = context.read<FileManagerProvider>();

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) {
        return Container(
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.15),
                blurRadius: 24,
                offset: const Offset(0, -4),
              ),
            ],
          ),
          child: SafeArea(
            child: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 38,
                        height: 4,
                        margin: const EdgeInsets.only(top: 4, bottom: 16),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 8),
                      child: Text(
                        L10n.of(context).selectStorageDrive,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                          fontSize: 18,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    ...provider.storageVolumes.map((vol) {
                      final isSelected = _activeRootPath == vol.path;
                      return Card(
                        margin: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                        color: isSelected ? theme.colorScheme.primaryContainer.withValues(alpha: 0.4) : theme.colorScheme.surfaceVariant.withValues(alpha: 0.3),
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                          side: BorderSide(
                            color: isSelected ? theme.colorScheme.primary : Colors.transparent,
                            width: 1.5,
                          ),
                        ),
                        child: ListTile(
                          contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                          leading: Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color: isSelected ? theme.colorScheme.primary : theme.colorScheme.primary.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Icon(
                              vol.isInternal ? Broken.folder_open : Icons.sd_storage_rounded,
                              color: isSelected ? theme.colorScheme.onPrimary : theme.colorScheme.primary,
                              size: 24,
                            ),
                          ),
                          title: Text(
                            vol.isInternal ? L10n.of(context).msg21cefa9b : vol.name,
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 15,
                              color: theme.colorScheme.onSurface,
                            ),
                          ),
                          subtitle: Text(
                            vol.path,
                            style: TextStyle(
                              fontSize: 12,
                              color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: isSelected
                              ? Icon(Icons.check_circle, color: theme.colorScheme.primary, size: 24)
                              : null,
                          onTap: () {
                            Navigator.pop(ctx);
                            setState(() {
                              _activeRootPath = vol.path;
                              _selectedPaths.clear();
                            });
                            _loadDirectory(vol.path);
                          },
                        ),
                      );
                    }),
                    Card(
                      margin: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                      color: _activeRootPath == '/' ? theme.colorScheme.primaryContainer.withValues(alpha: 0.4) : theme.colorScheme.surfaceVariant.withValues(alpha: 0.3),
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                        side: BorderSide(
                          color: _activeRootPath == '/' ? theme.colorScheme.primary : Colors.transparent,
                          width: 1.5,
                        ),
                      ),
                      child: ListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                        leading: Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: _activeRootPath == '/' ? theme.colorScheme.primary : theme.colorScheme.primary.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(
                            Broken.cpu,
                            color: _activeRootPath == '/' ? theme.colorScheme.onPrimary : theme.colorScheme.primary,
                            size: 24,
                          ),
                        ),
                        title: Text(
                          L10n.of(context).msgd730e478,
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 15,
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                        subtitle: Text(
                          '/',
                          style: TextStyle(
                            fontSize: 12,
                            color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                          ),
                        ),
                        trailing: _activeRootPath == '/'
                            ? Icon(Icons.check_circle, color: theme.colorScheme.primary, size: 24)
                            : null,
                        onTap: () {
                          Navigator.pop(ctx);
                          setState(() {
                            _activeRootPath = '/';
                            _selectedPaths.clear();
                          });
                          _loadDirectory('/');
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// Single entry (list state). Directly reuse the FolderItem / FileItem of the "File Browser" so
  /// that the selector has the same appearance as the browser (same set of cards, icons,
  /// thumbnails, and selection styles). showActionMenu: false - The selector does not need to be
  /// renamed/deleted/set as homepage, etc.
  Widget _buildListItem(FileItemModel item, {required double iconScale, required double paddingMultiplier}) {
    final isSelected = _selectedPaths.contains(item.path);
    if (item.isDirectory) {
      return FolderItem(
        folder: item,
        isSelected: isSelected,
        iconScale: iconScale,
        itemPaddingMultiplier: paddingMultiplier,
        showActionMenu: false,
        onTap: () => _loadDirectory(item.path),
        onLongPress: () => _toggleSelect(item.path),
        onIconTap: () => _loadDirectory(item.path),
        onAction: (_) {},
      );
    }
    return FileItem(
      file: item,
      isSelected: isSelected,
      iconScale: iconScale,
      itemPaddingMultiplier: paddingMultiplier,
      showActionMenu: false,
      onTap: () => _toggleSelect(item.path),
      onLongPress: () => _toggleSelect(item.path),
      onIconTap: () => _toggleSelect(item.path),
      onAction: (_) {},
    );
  }

  /// A single item (grid state) also reuses the browser's FolderGridItem / FileGridItem.
  Widget _buildGridItem(FileItemModel item, {required double iconScale, required double paddingMultiplier}) {
    final isSelected = _selectedPaths.contains(item.path);
    if (item.isDirectory) {
      return FolderGridItem(
        folder: item,
        isSelected: isSelected,
        iconScale: iconScale,
        itemPaddingMultiplier: paddingMultiplier,
        showActionMenu: false,
        onTap: () => _loadDirectory(item.path),
        onLongPress: () => _toggleSelect(item.path),
        onIconTap: () => _loadDirectory(item.path),
        onAction: (_) {},
      );
    }
    return FileGridItem(
      file: item,
      isSelected: isSelected,
      iconScale: iconScale,
      itemPaddingMultiplier: paddingMultiplier,
      showActionMenu: false,
      onTap: () => _toggleSelect(item.path),
      onLongPress: () => _toggleSelect(item.path),
      onIconTap: () => _toggleSelect(item.path),
      onAction: (_) {},
    );
  }

  Widget _buildBody(BuildContext context, {required bool isGrid, required double iconScale, required double paddingMultiplier}) {
    final mediaQuery = MediaQuery.of(context);
    // FAB is suspended above the body and leaves a clickable area for the items at the end of the list.
    // Otherwise, the files/folders at the bottom will be obscured by the "Add Selected" button and cannot be selected.
    final hasFab = widget.pickDirectory || _selectedPaths.isNotEmpty;
    final bottomPadding = hasFab
        ? mediaQuery.padding.bottom + 88 // FAB height 56 + margin 16 + buffer
        : mediaQuery.padding.bottom + 8;

    return CustomScrollView(
      controller: _scrollController,
      physics: const BouncingScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: EdgeInsets.only(
            top: 8,
            bottom: bottomPadding,
            left: isGrid ? 16 : 0,
            right: isGrid ? 16 : 0,
          ),
          sliver: isGrid
              ? SliverGrid(
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: (mediaQuery.size.width / (110 * iconScale)).floor().clamp(2, 10),
                    mainAxisSpacing: (12 * paddingMultiplier).clamp(4.0, 24.0),
                    crossAxisSpacing: (12 * paddingMultiplier).clamp(4.0, 24.0),
                    childAspectRatio: 0.75,
                  ),
                  delegate: SliverChildBuilderDelegate(
                    (context, index) => _buildGridItem(
                      _items[index],
                      iconScale: iconScale,
                      paddingMultiplier: paddingMultiplier,
                    ),
                    childCount: _items.length,
                  ),
                )
              : SliverList(
                  delegate: SliverChildBuilderDelegate(
                    (context, index) => _buildListItem(
                      _items[index],
                      iconScale: iconScale,
                      paddingMultiplier: paddingMultiplier,
                    ),
                    childCount: _items.length,
                  ),
                ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // View states are shared with File Browser (grid/list, icon scaling, item spacing),
    // The selector therefore looks exactly like the browser; the user switches views here and the browser switches accordingly.
    final isGrid = context.select<FileManagerProvider, bool>((p) => p.isGridView);
    final iconScale = context.select<FileManagerProvider, double>((p) => p.iconScale);
    final paddingMultiplier = context.select<FileManagerProvider, double>((p) => p.itemPaddingMultiplier);

    return PopScope(
      canPop: _currentPath == _activeRootPath || _currentPath == '/',
      onPopInvoked: (didPop) async {
        if (didPop) return;
        await _goBack();
      },
      child: Scaffold(
        backgroundColor: theme.scaffoldBackgroundColor,
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Broken.arrow_left_2),
            onPressed: () async {
              if (!await _goBack()) {
                if (context.mounted) Navigator.pop(context, null);
              }
            },
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(widget.pickDirectory ? L10n.of(context).msg33b0b21c : L10n.of(context).ui_pick_files_folders, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              Text(_currentPath, style: TextStyle(fontSize: 12, color: theme.colorScheme.primary)),
            ],
          ),
          actions: [
            IconButton(
              icon: Icon(isGrid ? Broken.row_vertical : Broken.element_3),
              tooltip: L10n.of(context).ui_layout_mode,
              onPressed: () {
                HapticFeedback.selectionClick();
                context.read<FileManagerProvider>().setGridView(!isGrid);
              },
            ),
            IconButton(
              icon: const Icon(Broken.folder_add),
              tooltip: L10n.of(context).msgf3a485df,
              onPressed: _createFolder,
            ),
            IconButton(
              icon: const Icon(Icons.sd_storage_rounded),
              tooltip: L10n.of(context).selectStorageDrive,
              onPressed: () => _showStorageVolumeModal(context),
            ),
            if (_selectedPaths.isNotEmpty)
              IconButton(
                icon: const Icon(Broken.close_square),
                tooltip: L10n.of(context).msgff3200cc,
                onPressed: () => setState(() => _selectedPaths.clear()),
              ),
          ],
        ),
        body: _isLoading
            ? const Center(child: CircularProgressIndicator())
            : _items.isEmpty
                ? Center(child: Text(L10n.of(context).msg4614630a))
                : _buildBody(
                    context,
                    isGrid: isGrid,
                    iconScale: iconScale,
                    paddingMultiplier: paddingMultiplier,
                  ),
        floatingActionButton: widget.pickDirectory
            ? _selectedPaths.isNotEmpty
                ? FloatingActionButton.extended(
                    onPressed: () => Navigator.pop(context, _selectedPaths.toList()),
                    backgroundColor: theme.colorScheme.primary,
                    foregroundColor: theme.colorScheme.onPrimary,
                    icon: const Icon(Broken.folder_add),
                    label: Text(L10n.of(context).ui_pin_selected(_selectedPaths.length)),
                  )
                : FloatingActionButton.extended(
                    onPressed: () => Navigator.pop(context, [_currentPath]),
                    backgroundColor: theme.colorScheme.primary,
                    foregroundColor: theme.colorScheme.onPrimary,
                    icon: const Icon(Broken.folder_add),
                    label: Text(L10n.of(context).msg5dc1fa7b),
                  )
            : _selectedPaths.isNotEmpty
                ? FloatingActionButton.extended(
                    onPressed: () => Navigator.pop(context, _selectedPaths.toList()),
                    backgroundColor: theme.colorScheme.primary,
                    foregroundColor: theme.colorScheme.onPrimary,
                    icon: const Icon(Broken.add),
                    label: Text(L10n.of(context).ui_add_selected(_selectedPaths.length)),
                  )
                : null,
      ),
    );
  }
}
