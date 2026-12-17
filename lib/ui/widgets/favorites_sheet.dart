import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../providers/file_manager_provider.dart';
import 'file_action_dialogs.dart';
import '../../services/preferences_service.dart';
import '../../services/network_connections_service.dart';

/// Favorites bottom panel.
///
/// v3.1.x: The original "right drawer" is offline as a whole and changed to a half-screen panel that pops up from the **bottom** (aligned MT / NP
/// Manager bookmark interaction). Evoking entrance:
/// 1. The "Favorites" item in the left drawer (the location of the original "Settings"), see HomeScreen._openFavoritesFromDrawer;
/// 2. Bottom navigation bar slide-up gesture, see HomeScreen._buildNavBottomBar (**Only when the navigation bar is turned on**);
/// 3. Slide up the operation bar at the bottom of the browsing page, see DirectoryScreen._buildCollapsibleBrowseActionBar
/// (The only bottom gesture entry when the navigation bar is closed);
/// 4. For the "Favorites" entry in the left drawer global search, see feature_search_index.
/// ⚠️ The slide-up hot zone** must not be attached to the bottom edge of the screen** - it belongs to the edge recognition area of the system gesture navigation.
/// Swiping up will be snatched away by the system (actual test on a real machine: the panel cannot pop up, and system gestures are accidentally touched).
///
/// Panel height **Content adaptive**: The more the group is folded, the shorter the panel will be,
/// and the more the group is expanded, the taller it will be. The maximum is about 68% of the
/// screen height. After that, the internal list of the panel will scroll (`Flexible` +
/// `SingleChildScrollView`). ⚠️ Therefore, `Expanded`** cannot be used here - the height of the
/// panel is determined by the content, and `Expanded` is only suitable for situations where the
/// height of the parent has been determined (the old drawer is full height, so it can be used).
class FavoritesSheet extends StatefulWidget {
  /// Click Favorites and switch to the browse page.
  final VoidCallback? onNavigateToBrowse;

  /// Collection data sources. Passed in by [show], and hung to the dialog subtree as
  /// [ChangeNotifierProvider] for subscription by `context.watch` inside the panel (the panel is
  /// automatically rebuilt + height adaptive after addition or deletion of favorites).
  final FileManagerProvider provider;

  const FavoritesSheet({
    super.key,
    required this.provider,
    this.onNavigateToBrowse,
  });

  /// Pop up the favorites panel from the bottom.
  ///
  /// It can be called from the category page/browse page/transfer page/settings page: the dialog is
  /// hung on the Navigator and has nothing to do with the page when it is called.
  static Future<void> show(
    BuildContext context, {
    required FileManagerProvider provider,
    VoidCallback? onNavigateToBrowse,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      // Explicitly inject Provider: the context of the dialog is hung under the Navigator and the calling location cannot be found
      // Provider in the widget tree.
      builder: (_) => ChangeNotifierProvider<FileManagerProvider>.value(
        value: provider,
        child: FavoritesSheet(
          provider: provider,
          onNavigateToBrowse: onNavigateToBrowse,
        ),
      ),
    );
  }

  @override
  State<FavoritesSheet> createState() => _FavoritesSheetState();
}

class _FavoritesSheetState extends State<FavoritesSheet> {
  late Set<String> _collapsedGroups;

  @override
  void initState() {
    super.initState();
    _collapsedGroups = PreferencesService.getFavoritesGroupCollapsed();
  }

  @override
  Widget build(BuildContext context) {
    // Subscription provider: It will be automatically rebuilt after adding, deleting or renaming the collection, and the panel height will also be re-adapted accordingly.
    context.watch<FileManagerProvider>();
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    // The maximum panel height is about 68% of the screen height; when the content is insufficient, it will be shortened according to the actual content (see Flexible below).
    final maxHeight = MediaQuery.of(context).size.height * 0.68;

    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      alignment: Alignment.bottomCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildDragHandle(theme),
            _buildHeader(context, theme, l10n),
            // Flexible (not Expanded): The content is short → the panel is short; the content is super high → it is full
            // scrolled by the inner SingleChildScrollView after maxHeight.
            Flexible(
              child: SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (widget.provider.favorites.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Text(
                          l10n.msg551f98ba,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              color: theme.colorScheme.onSurface.withValues(alpha: 0.5)),
                        ),
                      )
                    else
                      ..._buildGroupedFavorites(context),

                    // Leave the bottom blank to include the height of the gesture bar to prevent the last item from sticking to the system navigation bar.
                    SizedBox(height: 12 + MediaQuery.of(context).padding.bottom),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Small handle on top: Tip that this is a bottom panel that slides down to close.
  Widget _buildDragHandle(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 4),
      child: Container(
        width: 36,
        height: 4,
        decoration: BoxDecoration(
          color: theme.colorScheme.onSurface.withValues(alpha: 0.22),
          borderRadius: BorderRadius.circular(2),
        ),
      ),
    );
  }

  /// Panel title row: icon + "Favorites" + New Favorites button + Swipe up to prompt small text.
  Widget _buildHeader(BuildContext context, ThemeData theme, L10n l10n) {
    // Local cache of slide-up switch status: switching within the panel is reflected immediately, and will be cached after leaving the panel
    // PreferencesService is persistent, and the two gesture portals read the same value.
    final swipeUpEnabled = PreferencesService.getSwipeUpToFavorites();
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 6, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Broken.folder_favorite, color: theme.colorScheme.primary, size: 26),
              const SizedBox(width: 14),
              Expanded(
                child: Text(
                  l10n.ui_favorites,
                  style: TextStyle(
                    color: theme.colorScheme.onSurface,
                    fontSize: 21,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
              IconButton(
                icon: Icon(Broken.add_circle, color: theme.colorScheme.primary, size: 26),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                tooltip: l10n.ui_new_favorite,
                onPressed: () => _showAddFavoriteDialog(context),
              ),
            ],
          ),
          const SizedBox(height: 3),
          Padding(
            padding: const EdgeInsets.only(left: 40),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        l10n.ui_favorites_swipe_hint,
                        style: TextStyle(
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
                          fontSize: 12,
                        ),
                      ),
                    ),
                    // Issue #85: Switch "Swipe up to open favorites" directly in the description column, which is enabled by default.
                    Transform.scale(
                      scale: 0.85,
                      child: Switch(
                        value: swipeUpEnabled,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        onChanged: (enabled) {
                          PreferencesService.saveSwipeUpToFavorites(enabled);
                          setState(() {});
                        },
                      ),
                    ),
                  ],
                ),
                // When the collection is empty, there are no items to drag and there is no need to prompt for sorting.
                if (widget.provider.favorites.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    l10n.ui_favorites_reorder_hint,
                    style: TextStyle(
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.45,
                      ),
                      fontSize: 12,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Drag sorting relies on a stable and unique item key: New collections must contain `id`, and
  /// historical data may only have path, so use path + isRemote to find out (the same path can be
  /// saved locally or remotely).
  ValueKey<String> _favoriteItemKey(Map<String, dynamic> fav) =>
      ValueKey<String>(
        'fav_${fav['id'] ?? '${fav['path']}_${fav['isRemote']}'}',
      );

  Widget _buildFavoriteItem(
    BuildContext context, {
    required Map<String, dynamic> fav,
    required VoidCallback onTap,
  }) {
    final name = fav['name'] as String;
    final isDirectory = fav['isDirectory'] as bool;
    final isRemote = fav['isRemote'] == true;
    final theme = Theme.of(context);
    return Padding(
      key: _favoriteItemKey(fav),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        child: Row(
          children: [
            // Main content: Click to open the collection.
            // ⚠️ Long press no longer pops up the menu - long press has been handed over to ReorderableListView for drag sorting
            // The hand gesture (hanging onLongPress at the same time) will compete with the drag gesture, which is expressed as "press and hold to pop up the menu.
            // Can't drag it"). Edit/delete is entered from the three-dot button on the right, and the functions are not reduced.
            Expanded(
              child: InkWell(
                onTap: onTap,
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Row(
                    children: [
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Icon(
                            isDirectory ? Broken.folder : Broken.document,
                            size: 22,
                            color: isDirectory ? theme.colorScheme.primary : theme.colorScheme.onSurface.withValues(alpha: 0.7),
                          ),
                          if (isRemote)
                            Positioned(
                              right: -3,
                              bottom: -3,
                              child: Container(
                                padding: const EdgeInsets.all(1.5),
                                decoration: BoxDecoration(
                                  color: theme.colorScheme.surface,
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(
                                  Broken.cloud,
                                  size: 9,
                                  color: theme.colorScheme.primary,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          name,
                          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            // Three-dot button on the right: three vertical dots (⋮), click to also pop up the "Edit/Delete" menu, align to the right
            IconButton(
              icon: Icon(
                Icons.more_vert,
                size: 22,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
              ),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              tooltip: L10n.of(context).ui_more,
              onPressed: () => _showItemMenu(context, fav),
            ),
          ],
        ),
      ),
    );
  }

  /// Handle favorite clicks: Whether local or remote, use the "New Tab Page" to open it, and no
  /// longer cover the activated Tab; in dual-window mode, the new tab will fall to the inactive
  /// side of the window. Remote collections require reestablishing the connection session (see
  /// [_openRemoteFavorite]), local collections are opened with addTab. In either case, switch to
  /// the browse page when finished.
  void _openFavorite(Map<String, dynamic> fav, BuildContext context) {
    final provider = widget.provider;
    final path = fav['path'] as String;
    final isDirectory = fav['isDirectory'] as bool;
    final isRemote = fav['isRemote'] == true;

    if (isRemote) {
      final connectionId = fav['connectionId'] as String?;
      if (connectionId != null) {
        final connections = NetworkConnectionsService.getConnections();
        final conn = connections.where((c) => c.id == connectionId).firstOrNull;
        if (conn != null) {
          _openRemoteFavorite(provider, conn, path, isDirectory, context);
          return;
        }
      }
      // The connection information is missing or deleted. Return to the local new tab page.
    }

    // Always open in a new tab (activated Tabs will no longer be overwritten);
    // In dual-window mode, addTab will automatically place the new tab in the inactive side window.
    if (isDirectory) {
      provider.addTab(path);
    } else {
      provider.addTab(p.dirname(path));
      // After jumping to the parent directory, open the file itself in a new tab
      provider.showFileInLocation(path);
      provider.openFile(context, path);
    }
    widget.onNavigateToBrowse?.call();
  }

  Future<void> _openRemoteFavorite(
    FileManagerProvider provider,
    dynamic connection,
    String path,
    bool isDirectory,
    BuildContext context,
  ) async {
    try {
      final remoteClient = FileManagerProvider.createRemoteClient(connection);
      await remoteClient.connect();
      await provider.openRemoteTab(remoteClient, connection);
      // openRemoteTab has loadedDirectory to rootPath. If the collection target is a subdirectory or the parent directory of the file, load it again.
      final targetPath = isDirectory ? path : p.dirname(path);
      if (targetPath != connection.rootPath) {
        await provider.loadDirectory(targetPath);
      }
      // File Collection: Open the file itself after navigating to the parent directory
      if (!isDirectory) {
        provider.showFileInLocation(path);
        provider.openFile(context, path);
      }
    } catch (e) {
      // Fallback to local loadDirectory when connection fails
      provider.loadDirectory(isDirectory ? path : p.dirname(path));
    }
    widget.onNavigateToBrowse?.call();
  }

  /// Render a list of favorites by group. Collections without a group field will be classified into
  /// the "default group".
  List<Widget> _buildGroupedFavorites(BuildContext context) {
    final l10n = L10n.of(context);
    final favorites = widget.provider.favorites;

    final groups = <String, List<Map<String, dynamic>>>{};
    for (final fav in favorites) {
      final groupName = (fav['group'] as String?)?.trim();
      final key = groupName?.isNotEmpty == true ? groupName! : '';
      groups.putIfAbsent(key, () => []).add(fav);
    }

    final sortedKeys = groups.keys.toList()
      ..sort((a, b) {
        if (a.isEmpty && b.isNotEmpty) return -1;
        if (a.isNotEmpty && b.isEmpty) return 1;
        return a.compareTo(b);
      });

    return [
      for (final key in sortedKeys)
        _buildGroupSection(
          context,
          key,
          key.isEmpty ? l10n.ui_default_group : key,
          groups[key]!,
        ),
    ];
  }

  /// Folding block of a single collection group: title is on the left, supports folding/expanding,
  /// and state persistence.
  Widget _buildGroupSection(BuildContext context, String key, String groupName, List<Map<String, dynamic>> favs) {
    final theme = Theme.of(context);
    final collapsed = _collapsedGroups.contains(key);
    return ExpansionTile(
      key: ValueKey('fav_group_$key'),
      initiallyExpanded: !collapsed,
      onExpansionChanged: (expanded) {
        setState(() {
          if (expanded) {
            _collapsedGroups.remove(key);
          } else {
            _collapsedGroups.add(key);
          }
        });
        PreferencesService.saveFavoritesGroupCollapsed(_collapsedGroups);
      },
      tilePadding: const EdgeInsets.fromLTRB(16, 2, 16, 2),
      title: GestureDetector(
        onLongPress: key.isEmpty ? null : () => _showGroupMenu(context, key, groupName),
        child: Row(
          children: [
            Expanded(
              child: Text(
                groupName,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.primary,
                ),
                textAlign: TextAlign.left,
              ),
            ),
            Text(
              '${favs.length}',
              style: TextStyle(
                fontSize: 11,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
              ),
            ),
          ],
        ),
      ),
      childrenPadding: const EdgeInsets.only(bottom: 4),
      children: [
        // There is no point in dragging when there is only one item. Render it directly, eliminating a layer of reorder view.
        if (favs.length < 2)
          for (final fav in favs)
            _buildFavoriteItem(
              context,
              fav: fav,
              onTap: () {
                Navigator.pop(context);
                _openFavorite(fav, context);
              },
            )
        else
          _buildReorderableGroup(context, key, favs),
      ],
    );
  }

  /// Draggable list of favorites within a group.
  ///
  /// ⚠️ In the link "Bottom Panel → SingleChildScrollView → ExpansionTile",
  /// The following three points must be written correctly, otherwise it will either collapse or not roll:
  /// 1. `shrinkWrap + NeverScrollableScrollPhysics`: This list does not scroll by itself, and the height is based on the content.
  /// Open it, and the scrolling will be handed over to the outer ScrollView (otherwise both layers can scroll, and gestures will compete with each other);
  /// 2. `primary: false`: shrinkWrap’s scroll view does not explicitly turn off primary and will bind the primary scroll.
  /// Controller, conflicts with outer layer;
  /// 3. The item key must be stable and follow the item (see [_favoriteItemKey]), otherwise the animation will be rearranged
  /// Will admit mistakes.
  Widget _buildReorderableGroup(
    BuildContext context,
    String groupKey,
    List<Map<String, dynamic>> favs,
  ) {
    return ReorderableListView.builder(
      shrinkWrap: true,
      primary: false,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      itemCount: favs.length,
      // onReorderItem (instead of the obsolete onReorder): the newIndex given by the callback has been pressed "Remove first"
      // Insert it again. After conversion, hand it to the provider as it is. Do not add -1 on the UI side.
      onReorderItem: (oldIndex, newIndex) =>
          widget.provider.reorderFavoriteInGroup(groupKey, oldIndex, newIndex),
      itemBuilder: (context, index) {
        final fav = favs[index];
        return _buildFavoriteItem(
          context,
          fav: fav,
          onTap: () {
            Navigator.pop(context);
            _openFavorite(fav, context);
          },
        );
      },
    );
  }

  /// Edit existing collection: A dialog box pops up to modify the name/path/group, and then write
  /// it back.
  Future<void> _editFavorite(Map<String, dynamic> fav) async {
    final provider = widget.provider;
    final initialGroup = (fav['group'] as String?)?.trim().isNotEmpty == true ? fav['group'] as String : null;
    final result = await FileActionDialogs.showFavoriteEditor(
      context,
      existingGroups: _existingGroups(),
      initialPath: fav['path'] as String,
      initialName: fav['name'] as String,
      initialGroup: initialGroup,
    );
    if (result == null) return;
    // Check whether it conflicts with other collections when the path is changed
    if (provider.isFavorite(result.path) && result.path != fav['path']) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(L10n.of(context).msg_favorite_exists)),
      );
      return;
    }
    provider.updateFavorite(
      fav,
      name: result.name,
      path: result.path,
      group: result.group ?? '',
    );
  }

  /// Long press the group title: the rename/delete group menu will pop up (the default group key is
  /// empty and does not respond).
  void _showGroupMenu(BuildContext context, String key, String groupName) {
    final l10n = L10n.of(context);
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(Broken.edit_2, size: 22),
              title: Text(l10n.ui_rename_group),
              onTap: () {
                Navigator.pop(ctx);
                _renameGroup(key, groupName);
              },
            ),
            ListTile(
              leading: Icon(Broken.trash, size: 22, color: Colors.redAccent),
              title: Text(l10n.ui_delete_group),
              onTap: () {
                Navigator.pop(ctx);
                _deleteGroup(key, groupName);
              },
            ),
          ],
        ),
      ),
    );
  }

  /// Rename a group: pop up the input box and update the group fields of all favorites under the
  /// group to the new name.
  Future<void> _renameGroup(String oldGroup, String oldName) async {
    final l10n = L10n.of(context);
    final controller = TextEditingController(text: oldName);
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.ui_rename_group),
        content: TextField(
          controller: controller,
          decoration: InputDecoration(labelText: l10n.ui_group_name),
          autofocus: true,
          textInputAction: TextInputAction.done,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.ui_cancel),
          ),
          TextButton(
            onPressed: () {
              final v = controller.text.trim();
              if (v.isEmpty || v == oldGroup) {
                Navigator.pop(ctx);
                return;
              }
              Navigator.pop(ctx, v);
            },
            child: Text(l10n.ui_save),
          ),
        ],
      ),
    );
    if (newName == null || newName == oldGroup) return;
    widget.provider.renameFavoriteGroup(oldGroup, newName);
  }

  /// Delete group: Delete all collections under this group after confirming twice.
  Future<void> _deleteGroup(String group, String groupName) async {
    final l10n = L10n.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.ui_delete_group),
        content: Text(l10n.msg_delete_group_confirm(groupName)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.ui_cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.ui_delete, style: const TextStyle(color: Colors.redAccent)),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      widget.provider.deleteFavoriteGroup(group);
    }
  }

  /// Long press the favorite item: the edit/delete menu will pop up.
  void _showItemMenu(BuildContext context, Map<String, dynamic> fav) {
    final l10n = L10n.of(context);
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(Broken.edit_2, size: 22),
              title: Text(l10n.ui_edit),
              onTap: () {
                Navigator.pop(ctx);
                _editFavorite(fav);
              },
            ),
            ListTile(
              leading: Icon(Broken.trash, size: 22, color: Colors.redAccent),
              title: Text(l10n.ui_delete),
              onTap: () {
                Navigator.pop(ctx);
                widget.provider.removeFavorite(fav['path'] as String);
              },
            ),
          ],
        ),
      ),
    );
  }

  /// The "Add as Favorites" dialog box pops up: customize path, name, group (including new group).
  Future<void> _showAddFavoriteDialog(BuildContext context) async {
    final l10n = L10n.of(context);
    final pathController = TextEditingController();
    final nameController = TextEditingController();
    final newGroupController = TextEditingController();

    final existingGroups = _existingGroups();
    const newGroupValue = '__new__';
    String? selectedGroup;

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) {
          return AlertDialog(
            title: Text(l10n.ui_add_to_favorites),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: pathController,
                    decoration: InputDecoration(labelText: l10n.ui_path),
                    keyboardType: TextInputType.text,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: nameController,
                    decoration: InputDecoration(labelText: l10n.ui_name),
                    keyboardType: TextInputType.text,
                  ),
                  const SizedBox(height: 12),
                  InputDecorator(
                    decoration: InputDecoration(labelText: l10n.ui_group),
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<String?>(
                        value: selectedGroup,
                        isDense: true,
                        isExpanded: true,
                        items: [
                          DropdownMenuItem(value: null, child: Text(l10n.ui_default_group)),
                          ...existingGroups.map(
                            (g) => DropdownMenuItem(value: g, child: Text(g)),
                          ),
                          DropdownMenuItem(value: newGroupValue, child: Text(l10n.ui_new_group)),
                        ],
                        onChanged: (value) => setState(() => selectedGroup = value),
                      ),
                    ),
                  ),
                  if (selectedGroup == newGroupValue) ...[
                    const SizedBox(height: 12),
                    TextField(
                      controller: newGroupController,
                      decoration: InputDecoration(labelText: l10n.ui_group_name),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: Text(l10n.ui_cancel),
              ),
              TextButton(
                onPressed: () {
                  final path = pathController.text.trim();
                  final name = nameController.text.trim();
                  if (path.isEmpty) {
                    ScaffoldMessenger.of(ctx).showSnackBar(
                      SnackBar(content: Text(l10n.msg_please_enter_path)),
                    );
                    return;
                  }
                  if (name.isEmpty) {
                    ScaffoldMessenger.of(ctx).showSnackBar(
                      SnackBar(content: Text(l10n.msg_please_enter_name)),
                    );
                    return;
                  }

                  String? group;
                  if (selectedGroup == newGroupValue) {
                    group = newGroupController.text.trim();
                    if (group.isEmpty) {
                      ScaffoldMessenger.of(ctx).showSnackBar(
                        SnackBar(content: Text(l10n.msg_please_enter_group_name)),
                      );
                      return;
                    }
                  } else {
                    group = selectedGroup;
                  }

                  if (widget.provider.isFavorite(path)) {
                    ScaffoldMessenger.of(ctx).showSnackBar(
                      SnackBar(content: Text(l10n.msg_favorite_exists)),
                    );
                    return;
                  }

                  widget.provider.addFavorite(path, name, true, group: group);
                  Navigator.of(ctx).pop();
                },
                child: Text(l10n.ui_add),
              ),
            ],
          );
        },
      ),
    );
  }

  List<String> _existingGroups() {
    final groups = <String>{};
    for (final fav in widget.provider.favorites) {
      final group = (fav['group'] as String?)?.trim();
      if (group?.isNotEmpty == true) groups.add(group!);
    }
    return groups.toList()..sort();
  }
}