import 'package:auto_size_text/auto_size_text.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../core/app_version.dart';
import '../../providers/file_manager_provider.dart';
import '../screens/global_search_screen.dart';
import '../screens/wake_on_lan_screen.dart';
import '../screens/vault_lock_screen.dart';
import '../screens/ftp_server_screen.dart';
import '../../services/network_connections_service.dart';
import '../../services/remote/smart_fallback_client.dart';
import '../screens/network_connection_wizard_screen.dart';
import '../screens/network_category_screen.dart';
import '../../models/network_connection_model.dart';
import '../../services/remote_guard_service.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

import '../screens/about_screen.dart';
import '../screens/update_screen.dart';
import '../screens/web_sharing_screen.dart';
import '../../providers/media_provider.dart';
import 'quick_categories_grid.dart';
import 'liquid_pressable.dart';
import '../screens/recycle_bin_screen.dart';
import '../screens/quick_transfer_screen.dart';
import '../screens/qr_scanner_screen.dart';
import '../screens/text_editor_screen.dart';
import '../../services/preferences_service.dart';
import '../navigation/shell_navigator.dart';

class Z3nF113Drawer extends StatefulWidget {
  final VoidCallback toggleTheme;
  final Function(int)? onNavigateTab;
  final double? width;

  /// "Favorites" item: implemented by HomeScreen (the bottom favorites panel pops up after closing
  /// the drawer).
  final VoidCallback? onOpenFavorites;

  const Z3nF113Drawer({
    super.key,
    required this.toggleTheme,
    this.onNavigateTab,
    this.width,
    this.onOpenFavorites,
  });

  @override
  State<Z3nF113Drawer> createState() => _Z3nF113DrawerState();
}

class _Z3nF113DrawerState extends State<Z3nF113Drawer> {
  // The expansion status of each column, the key corresponds to the sectionKey of persistent storage
  late final Map<String, bool> _sectionExpanded = {};

  @override
  void initState() {
    super.initState();
    // Restore the expanded state of each column from persistent storage, and collapse by default
    const keys = ['local', 'network', 'categories', 'tools', 'settings'];
    for (final key in keys) {
      _sectionExpanded[key] = PreferencesService.getDrawerSectionExpanded(key);
    }
  }

  void _toggleSection(String key, bool expanded) {
    setState(() {
      _sectionExpanded[key] = expanded;
    });
    PreferencesService.saveDrawerSectionExpanded(key, expanded);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final fileManager = context.watch<FileManagerProvider>();
    final mediaProvider = context.watch<MediaProvider>();
    final connections = NetworkConnectionsService.getConnections();
    final allCategoriesMap = QuickCategoriesGrid.getAllCategoriesMap(context, isDark, widget.onNavigateTab ?? (index) {});
    final activeLabels = mediaProvider.categoryOrder
        .where((label) => mediaProvider.activeCategories.contains(label) && allCategoriesMap.containsKey(label))
        .toList();
    final activeList = activeLabels.map((label) => allCategoriesMap[label]!).toList();

    return Drawer(
      width: widget.width,
      backgroundColor: theme.scaffoldBackgroundColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.only(topRight: Radius.circular(28), bottomRight: Radius.circular(28)),
      ),
      child: SafeArea(
        child: Column(
          children: [
            // Header Banner
            _buildDrawerHeader(context, theme, isDark),
            const SizedBox(height: 8),

            // Scrollable Menu Items
            Expanded(
              child: SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // ===== Local =====
                    _buildExpandableSection(
                      context,
                      sectionKey: 'local',
                      icon: Broken.folder,
                      title: L10n.of(context).ui_nav,
                      children: [
                        for (final vol in fileManager.storageVolumes)
                          _buildDrawerTile(
                            context,
                            icon: vol.isInternal ? Broken.folder_open : Icons.sd_storage_rounded,
                            title: _getLocalizedVolumeName(context, vol),
                            isSelected: fileManager.rootPath == vol.path,
                            onTap: () {
                              Navigator.pop(context);
                              fileManager.setRootPath(vol.path);
                              fileManager.loadDirectory(vol.path);
                              widget.onNavigateTab?.call(1);
                            },
                          ),
                        _buildDrawerTile(
                          context,
                          icon: Broken.cpu,
                          title: L10n.of(context).msgd730e478,
                          isSelected: fileManager.rootPath == '/',
                          onTap: () {
                            Navigator.pop(context);
                            fileManager.setRootPath('/');
                            fileManager.loadDirectory('/');
                            widget.onNavigateTab?.call(1);
                          },
                        ),
                        _buildDrawerTile(
                          context,
                          icon: Broken.search_normal,
                          title: L10n.of(context).msg681c0f39,
                          onTap: () {
                            Navigator.pop(context);
                            Navigator.push(context, MaterialPageRoute(builder: (_) => const GlobalSearchScreen()));
                          },
                        ),
                        _buildDrawerTile(
                          context,
                          icon: Broken.trash,
                          title: L10n.of(context).ui_recycle_bin,
                          onTap: () {
                            Navigator.pop(context);
                            ShellNavigator.push(context, MaterialPageRoute(builder: (_) => const RecycleBinScreen()));
                          },
                        ),
                      ],
                    ),

                    // ===== Network =====
                    _buildExpandableSection(
                      context,
                      sectionKey: 'network',
                      icon: Broken.cloud_connection,
                      title: L10n.of(context).msgf13fc21c,
                      children: [
                        _buildDrawerTile(
                          context,
                          icon: Broken.wifi,
                          title: L10n.of(context).ftp2,
                          onTap: () {
                            Navigator.pop(context);
                            ShellNavigator.push(context, MaterialPageRoute(builder: (_) => const FtpServerScreen()));
                          },
                        ),
                        _buildDrawerTile(
                          context,
                          icon: Icons.language_rounded,
                          title: L10n.of(context).ui_web_share,
                          onTap: () {
                            Navigator.pop(context);
                            ShellNavigator.push(context, MaterialPageRoute(builder: (_) => const WebSharingScreen()));
                          },
                        ),
                        ..._buildConnectionTiles(context, connections),
                        _buildDrawerTile(
                          context,
                          icon: Icons.add_link_rounded,
                          title: L10n.of(context).msg41e625d1,
                          onTap: () async {
                            final navigator = Navigator.of(context);
                            navigator.pop(); // close drawer
                            final added = await navigator.push<bool>(
                              MaterialPageRoute(
                                builder: (_) => const NetworkConnectionWizardScreen(),
                              ),
                            );
                            // After the addition is successful, it jumps to the saved connection list page, which is consistent with the classification page - network behavior.
                            if (added == true && navigator.mounted) {
                              await ShellNavigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (_) => NetworkCategoryScreen(onNavigateTab: widget.onNavigateTab),
                                ),
                              );
                            }
                          },
                        ),
                      ],
                    ),

                    // ===== Category =====
                    _buildExpandableSection(
                      context,
                      sectionKey: 'categories',
                      icon: Icons.category_rounded,
                      title: L10n.of(context).cat_quick_categories,
                      children: [
                        ...activeList.map((cat) {
                          final label = cat['label'] as String;
                          final icon = cat['icon'] as IconData;
                          final action = cat['action'] as VoidCallback?;
                          final iconKey = null;

                          return _buildDrawerTile(
                            context,
                            iconKey: iconKey,
                            icon: icon,
                            title: label,
                            onTap: () {
                              Navigator.pop(context);
                              action?.call();
                            },
                          );
                        }),
                        _buildDrawerTile(
                          context,
                          icon: Icons.edit_note_rounded,
                          title: L10n.of(context).msge7d18d73,
                          onTap: () {
                            Navigator.pop(context);
                            QuickCategoriesGrid.showCustomizeDialog(context, widget.onNavigateTab);
                          },
                        ),
                        _buildDrawerTile(
                          context,
                          icon: Broken.link,
                          title: PreferencesService.getTransfersEntryLabel() ??
                              L10n.of(context).ui_transfers,
                          onTap: () {
                            Navigator.pop(context);
                            widget.onNavigateTab?.call(2);
                          },
                        ),
                        _buildDrawerTile(
                          context,
                          icon: Broken.setting_2,
                          title: PreferencesService.getSettingsEntryLabel() ??
                              L10n.of(context).cat_settings,
                          onTap: () {
                            Navigator.pop(context);
                            widget.onNavigateTab?.call(3);
                          },
                        ),
                      ],
                    ),

                    // ===== Tools =====
                    _buildExpandableSection(
                      context,
                      sectionKey: 'tools',
                      icon: Icons.home_repair_service,
                      title: L10n.of(context).drawer_tools,
                      children: [
                        _buildDrawerTile(
                          context,
                          icon: Broken.lock,
                          title: L10n.of(context).msgbb590f19,
                          onTap: () {
                            Navigator.pop(context);
                            Navigator.push(context, MaterialPageRoute(builder: (_) => const VaultLockScreen()));
                          },
                        ),
                        _buildDrawerTile(
                          context,
                          icon: Broken.electricity,
                          title: L10n.of(context).wol_title,
                          onTap: () {
                            Navigator.pop(context);
                            ShellNavigator.push(context, MaterialPageRoute(builder: (_) => const WakeOnLanScreen()));
                          },
                        ),
                        _buildDrawerTile(
                          context,
                          icon: Broken.send_2,
                          title: L10n.of(context).quick_transfer,
                          onTap: () {
                            Navigator.pop(context);
                            Navigator.push(context, MaterialPageRoute(builder: (_) => const QuickTransferScreen()));
                          },
                        ),
                        _buildDrawerTile(
                          context,
                          icon: Broken.scan,
                          title: L10n.of(context).toolbox_scan,
                          onTap: () {
                            Navigator.pop(context);
                            Navigator.push(context, MaterialPageRoute(builder: (_) => const QrScannerScreen()));
                          },
                        ),
                        _buildDrawerTile(
                          context,
                          icon: Broken.document_text,
                          title: L10n.of(context).toolbox_text_editor,
                          onTap: () {
                            // Open an empty text editor directly; when you need to open an existing file, use "Import text file" in the upper right corner of the editor
                            final navigator = Navigator.of(context);
                            navigator.pop();
                            navigator.push(
                              MaterialPageRoute(
                                builder: (_) => const TextEditorScreen(),
                              ),
                            );
                          },
                        ),
                      ],
                    ),

                    // ===== Favorites =====
                    // v3.1.x: Swap with the "Settings" icon in the top bar - settings are moved to the top bar and favorites are dropped here
                    // (originally set location). After clicking, HomeScreen collapses the drawer and pops up the bottom favorites panel.
                    _buildDrawerTile(
                      context,
                      icon: Broken.folder_favorite,
                      title: L10n.of(context).ui_favorites,
                      isPrimary: true,
                      onTap: () => widget.onOpenFavorites?.call(),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 4.0),
                      child: Divider(color: theme.colorScheme.onSurface.withValues(alpha: 0.08), height: 1),
                    ),
                    _buildDrawerTile(
                      context,
                      icon: Broken.refresh_2,
                      title: L10n.of(context).ui_view_update,
                      isPrimary: true,
                      onTap: () {
                        Navigator.pop(context);
                        Navigator.push(context, MaterialPageRoute(builder: (_) => const UpdateScreen()));
                      },
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 4.0),
                      child: Divider(color: theme.colorScheme.onSurface.withValues(alpha: 0.08), height: 1),
                    ),
                    _buildDrawerTile(
                      context,
                      icon: Broken.info_circle,
                      title: L10n.of(context).z3nf1131,
                      isPrimary: true,
                      onTap: () {
                        Navigator.pop(context);
                        ShellNavigator.push(
                          context,
                          MaterialPageRoute(builder: (_) => const AboutZ3nF113Screen()),
                        );
                      },
                    ),

                    const SizedBox(height: 24),
                  ],
                ),
              ),
            ),

            // Footer Version Info
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12.0),
              child: FutureBuilder<String>(
                future: getAppVersion(),
                builder: (context, snapshot) {
                  final version = snapshot.data ?? '';
                  return Text(
                    version.isEmpty ? 'Z3nF113' : 'Z3nF113 v$version',
                    style: TextStyle(fontSize: 11.5, color: theme.colorScheme.onSurface.withValues(alpha: 0.4), fontWeight: FontWeight.w600),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildExpandableSection(
    BuildContext context, {
    required String sectionKey,
    required IconData icon,
    required String title,
    required List<Widget> children,
    bool showDivider = true,
  }) {
    final theme = Theme.of(context);
    final expanded = _sectionExpanded[sectionKey] ?? false;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 2.0),
          child: Theme(
            data: theme.copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
              leading: Icon(icon, size: 24, color: theme.colorScheme.onSurface.withValues(alpha: 0.8)),
              title: AutoSizeText(
                title,
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: theme.colorScheme.onSurface.withValues(alpha: 0.95)),
                maxLines: 1,
                minFontSize: 12,
                overflow: TextOverflow.ellipsis,
              ),
              iconColor: theme.colorScheme.primary,
              textColor: theme.colorScheme.primary,
              collapsedIconColor: theme.colorScheme.onSurface.withValues(alpha: 0.8),
              tilePadding: const EdgeInsets.symmetric(horizontal: 16.0),
              initiallyExpanded: expanded,
              onExpansionChanged: (val) => _toggleSection(sectionKey, val),
              children: children,
            ),
          ),
        ),
        if (showDivider)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 4.0),
            child: Divider(color: theme.colorScheme.onSurface.withValues(alpha: 0.08), height: 1),
          ),
      ],
    );
  }

  Widget _buildDrawerHeader(BuildContext context, ThemeData theme, bool isDark) {
    // Blue gradient card height: about 8% of the available height of the screen (approximately 10% of the drawer content area),
    // Lowering the upper limit to 72 ensures that the clamp becomes noticeably shorter to the naked eye and avoids the almost invisible changes from the previous 64~120 clamp.
    final screenH = MediaQuery.of(context).size.height;
    final safeTop = MediaQuery.of(context).padding.top;
    final usableH = screenH - safeTop;
    final cardHeight = (usableH * 0.10).clamp(48.0, 72.0);
    return Container(
      height: cardHeight,
      margin: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 4.0),
      padding: const EdgeInsets.symmetric(horizontal: 12.0),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: isDark
              ? [const Color(0xFF0F172A), const Color(0xFF1E293B)]
              : [theme.colorScheme.primary.withValues(alpha: 0.85), theme.colorScheme.primary],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: theme.colorScheme.primary.withValues(alpha: 0.25),
            blurRadius: 12,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.2),
              shape: BoxShape.circle,
            ),
            child: const Icon(Broken.folder, color: Colors.white, size: 20),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Z3nF113',
                  style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w700, letterSpacing: 0.3),
                ),
                const SizedBox(height: 0.5),
                Text(
                  L10n.of(context).msgeef7e30c,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: Colors.white.withValues(alpha: 0.8), fontSize: 11, fontWeight: FontWeight.w500),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _getLocalizedVolumeName(BuildContext context, StorageVolume vol) {
    final l10n = L10n.of(context);
    if (vol.isInternal) {
      return l10n.msg21cefa9b; // "Internal Storage" / "Internal Storage"
    }
    // SD Card / USB volumes
    if (vol.name.startsWith('SD Card')) {
      return l10n.msgbb34b7ec; // fallback if no specific SD card l10n
    }
    return vol.name;
  }

  Future<void> _deleteConnection(BuildContext context, NetworkConnectionModel conn) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(L10n.of(context).msg432fbb31, style: TextStyle(fontWeight: FontWeight.bold)),
        content: Text(L10n.of(context).msgdeleteconn(conn.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(L10n.of(context).ui_cancel),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red, foregroundColor: Colors.white),
            child: Text(L10n.of(context).ui_delete),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await NetworkConnectionsService.deleteConnection(conn.id);
      setState(() {});
    }
  }

  IconData _iconForConnection(NetworkConnectionModel conn) {
    if (FileManagerProvider.isSmbType(conn.type)) return Icons.dns_rounded;
    if (conn.type == 'FTP') return Icons.swap_horizontal_circle_rounded;
    if (conn.type == 'SFTP') return Icons.vpn_lock_rounded;
    if (conn.type == 'WebDav') return Icons.web_rounded;
    return Broken.wifi;
  }

  /// Drag sorting: first drop the drawer asynchronously (will be reflected immediately to
  /// [NetworkConnectionsService.getConnections]), and then redraw the drawer.
  ///
  /// ⚠️ The drawer displays **full** connections (unlike the "Network" category page, which filters
  /// out offline network disks), so here you can directly rearrange the entire table by id; writing
  /// back is still aligned with the [NetworkConnectionsService.reorderConnections] slot. ⚠️ The
  /// callback takes `onReorderItem` (not the abandoned `onReorder`): the newIndex frame has been
  /// converted according to "first remove and then insert", **cannot be -1**, otherwise dragging
  /// from bottom to top will be offset by one position.
  Future<void> _onReorderDrawerConnections(int oldIndex, int newIndex) async {
    if (oldIndex == newIndex) return;
    final list = NetworkConnectionsService.getConnections();
    if (oldIndex < 0 || oldIndex >= list.length) return;
    final moved = list.removeAt(oldIndex);
    list.insert(newIndex.clamp(0, list.length), moved);
    await NetworkConnectionsService.reorderConnections(list);
    if (mounted) setState(() {});
  }

  /// The list of saved connections under the network partition: if there are less than two,
  /// dragging has no meaning, and the list will be rendered directly.
  List<Widget> _buildConnectionTiles(
    BuildContext context,
    List<NetworkConnectionModel> connections,
  ) {
    if (connections.length < 2) {
      return [
        for (final conn in connections)
          _buildConnectionTile(
            context,
            conn: conn,
            icon: _iconForConnection(conn),
            title: conn.name,
          ),
      ];
    }
    return [_buildReorderableConnections(context, connections)];
  }

  /// ⚠️ Same as the favorites panel: embedded in "SingleChildScrollView → ExpansionTile", as follows
  /// The three points must be written correctly, otherwise they will either collapse or fail to roll:
  /// 1. `shrinkWrap + NeverScrollableScrollPhysics`: This list does not scroll, and the height is based on the content.
  /// Open and scroll to the outer layer of the drawer (both layers can scroll and grab each other's gestures);
  /// 2. `primary: false`: The scroll view of shrinkWrap is not explicitly turned off. Primary will be bound to the main scroll control.
  /// The controller conflicts with the outer layer;
  /// 3. The item key follows the item itself (see [ValueKey]), otherwise the rearrangement animation will recognize the wrong row.
  Widget _buildReorderableConnections(
    BuildContext context,
    List<NetworkConnectionModel> connections,
  ) {
    final theme = Theme.of(context);
    final hintColor = theme.colorScheme.onSurface.withValues(alpha: 0.4);
    return ReorderableListView.builder(
      shrinkWrap: true,
      primary: false,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      itemCount: connections.length,
      onReorderItem: _onReorderDrawerConnections,
      // There is no room for any second drag button to be embedded in the drawer, and a line of small text tells the user where the entrance is.
      // (Header does not participate in reflow, it is just an ordinary widget at the beginning of the list.)
      header: Padding(
        padding: const EdgeInsets.fromLTRB(28, 0, 8, 2),
        child: Text(
          L10n.of(context).ui_connection_reorder_hint,
          style: TextStyle(fontSize: 11, color: hintColor),
        ),
      ),
      itemBuilder: (context, index) {
        final conn = connections[index];
        return _buildConnectionTile(
          context,
          tileKey: ValueKey<String>('drawer_conn_${conn.id}'),
          conn: conn,
          icon: _iconForConnection(conn),
          title: conn.name,
        );
      },
    );
  }

  Widget _buildConnectionTile(
    BuildContext context, {
    Key? tileKey,
    required NetworkConnectionModel conn,
    required IconData icon,
    required String title,
  }) {
    final theme = Theme.of(context);

    void showOptionsSheet() {
      showModalBottomSheet(
        context: context,
        backgroundColor: Colors.transparent,
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
        builder: (ctx) {
          return Container(
            decoration: BoxDecoration(
              color: theme.scaffoldBackgroundColor,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            ),
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  leading: Icon(Broken.edit, color: theme.colorScheme.primary),
                  title: Text(L10n.of(context).drawer_edit_connection),
                  onTap: () async {
                    Navigator.pop(ctx);
                    // The password is visible on the editing page. Verify it first when remote protection is turned on and not unlocked PIN
                    if (!await RemoteGuardService.guard(context)) return;
                    await Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => NetworkConnectionWizardScreen(existingConnection: conn),
                      ),
                    );
                    setState(() {});
                  },
                ),
                ListTile(
                  leading: Icon(Icons.add_to_home_screen_rounded, color: theme.colorScheme.secondary),
                  title: Text(L10n.of(context).remote_shortcut_pin_title),
                  onTap: () async {
                    Navigator.pop(ctx);
                    try {
                      const ch = MethodChannel('com.n1g31.z3nf113/remote_shortcut');
                      final ok = await ch.invokeMethod<bool>('createPinnedShortcut', {
                        'connectionId': conn.id,
                        'title': conn.name,
                        'remotePath': conn.rootPath,
                      });
                      if (context.mounted && ok == true) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(L10n.of(context)
                                .remote_shortcut_pin_sent(conn.name)),
                            duration: const Duration(seconds: 2),
                          ),
                        );
                      }
                    } catch (_) {}
                  },
                ),
                ListTile(
                  leading: Icon(Icons.bolt_rounded, color: theme.colorScheme.primary),
                  title: Text(L10n.of(context).remote_intent_dialog_title),
                  onTap: () {
                    Navigator.pop(ctx);
                    showRemoteIntentHelpDialog(context, conn);
                  },
                ),
                ListTile(
                  leading: const Icon(Broken.trash, color: Colors.red),
                  title: Text(L10n.of(context).ui_delete),
                  onTap: () async {
                    Navigator.pop(ctx);
                    await _deleteConnection(context, conn);
                  },
                ),
                const SizedBox(height: 8),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: SizedBox(
                    width: double.infinity,
                    child: TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(L10n.of(context).ui_cancel),
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      );
    }

    return LiquidPressable(
      key: tileKey,
      pressScale: 1.03,
      child: Padding(
      padding: const EdgeInsets.only(left: 12.0, right: 4.0, top: 2.0, bottom: 2.0),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          onTap: () async {
            // Capture the reference first, and the context will become invalid after pop.
            final provider = context.read<FileManagerProvider>();
            final onNavigateTab = widget.onNavigateTab;
            final navigator = Navigator.of(context);
            final scaffoldMessenger = ScaffoldMessenger.of(context);
            // When remote protection is turned on and not unlocked, verify PIN before connecting
            if (!await RemoteGuardService.guard(context)) return;
            final client = FileManagerProvider.createRemoteClient(conn);
            try {
              await client.connect();
              // After the connection is successful, close the drawer and jump
              if (navigator.mounted) {
                navigator.pop();
                await provider.openRemoteTab(client, conn);
                onNavigateTab?.call(1);
              }
            } catch (e) {
              if (scaffoldMessenger.mounted) {
                scaffoldMessenger.showSnackBar(
                  SnackBar(content: Text(L10n.of(context).e13(e)), backgroundColor: Colors.redAccent),
                );
              }
            }
          },
          // ⚠️ The long press of the entire bar no longer pops up the menu - the long press has been handed over to the outer ReorderableListView as
          // Dragging the hand (hanging onLongPress at the same time will compete with the dragging gesture, showing "press and hold to pop up the menu,
          // Can't drag it"). Edit/delete is entered from the three-dot button on the right, and the functions are not reduced.
          borderRadius: BorderRadius.circular(16),
          splashColor: theme.colorScheme.primary.withValues(alpha: 0.15),
          highlightColor: theme.colorScheme.primary.withValues(alpha: 0.08),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16.0, 12.0, 0.0, 12.0),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Icon(icon, size: 22, color: theme.colorScheme.onSurface.withValues(alpha: 0.8)),
                const SizedBox(width: 16),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: theme.colorScheme.onSurface.withValues(alpha: 0.9)),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                GestureDetector(
                  onTap: showOptionsSheet,
                  behavior: HitTestBehavior.translucent,
                  child: SizedBox(
                    width: 32,
                    height: 32,
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: Icon(Icons.more_vert_rounded, size: 20, color: theme.colorScheme.onSurface.withValues(alpha: 0.5)),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      ),
    );
  }

  Widget _buildDrawerTile(
    BuildContext context, {
    Key? key,
    Key? iconKey,
    required IconData icon,
    required String title,
    required VoidCallback onTap,
    Widget? trailing,
    bool isSelected = false,
    bool isPrimary = false,
  }) {
    final theme = Theme.of(context);
    // The first-level columns use the same font style as _buildExpandableSection (fontSize 17 / w700)
    final fontSize = isPrimary ? 17.0 : 15.0;
    final fontWeight = isPrimary
        ? FontWeight.w700
        : (isSelected ? FontWeight.bold : FontWeight.w600);
    final color = isSelected
        ? theme.colorScheme.primary
        : theme.colorScheme.onSurface.withValues(alpha: isPrimary ? 0.95 : 0.9);
    return LiquidPressable(
      // The same set of springs as the bottom bar/breadcrumb: slightly bulging when pressed and rebound when released.
      // The number of drawer entries is small and there is no dragging. Just wrap the outermost layer.
      pressScale: 1.03,
      child: Padding(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 2.0),
      child: Material(
        color: isSelected ? theme.colorScheme.primary.withValues(alpha: 0.15) : Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(16),
          splashColor: theme.colorScheme.primary.withValues(alpha: 0.15),
          highlightColor: theme.colorScheme.primary.withValues(alpha: 0.08),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 16.0, vertical: trailing != null ? 4.0 : 12.0),
            child: Row(
              children: [
                Icon(key: iconKey, icon, size: 22, color: isSelected ? theme.colorScheme.primary : theme.colorScheme.onSurface.withValues(alpha: 0.8)),
                const SizedBox(width: 16),
                Expanded(
                  child: AutoSizeText(
                    title,
                    style: TextStyle(fontSize: fontSize, fontWeight: fontWeight, color: color),
                    maxLines: 1,
                    minFontSize: 12,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (trailing != null) trailing,
              ],
            ),
          ),
        ),
      ),
      ),
    );
  }
}
