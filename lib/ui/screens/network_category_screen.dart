import '../../services/remote/smart_fallback_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../models/network_connection_model.dart';
import '../../services/network_connections_service.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/remote_guard_service.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

import 'network_connection_wizard_screen.dart';
import '../widgets/circled_back_button.dart';

class NetworkCategoryScreen extends StatefulWidget {
  final Function(int)? onNavigateTab;

  const NetworkCategoryScreen({super.key, this.onNavigateTab});

  @override
  State<NetworkCategoryScreen> createState() => _NetworkCategoryScreenState();
}

class _NetworkCategoryScreenState extends State<NetworkCategoryScreen> {
  List<NetworkConnectionModel> _connections = [];
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadConnections();
  }

  void _loadConnections() {
    setState(() {
      _connections = NetworkConnectionsService.getConnections();
      _isLoading = false;
    });
  }

  IconData _getIconForType(String type) {
    if (FileManagerProvider.isSmbType(type)) return Icons.dns_rounded;
    switch (type) {
      case 'FTP':
        return Icons.swap_horizontal_circle_rounded;
      case 'SFTP':
        return Icons.vpn_lock_rounded;
      case 'WebDav':
        return Icons.web_rounded;
      default:
        return Broken.wifi;
    }
  }

  Color _getColorForType(String type) {
    if (FileManagerProvider.isSmbType(type)) return const Color(0xFF5B21B6);
    switch (type) {
      case 'FTP':
        return const Color(0xFFF97316);
      case 'SFTP':
        return const Color(0xFF0D9488);
      case 'WebDav':
        return const Color(0xFFE11D48);
      default:
        return const Color(0xFF00BCD4);
    }
  }

  Future<void> _deleteConnection(NetworkConnectionModel conn) async {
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
      _loadConnections();
    }
  }

  /// Drag sorting: First rearrange locally so that the UI can catch up immediately, and then place
  /// the order asynchronously.
  ///
  /// ⚠️ It's okay to use [_connections] directly to rearrange, but you can't use it to overwrite
  /// the entire storage: that's a subset of the full list. The actual writeback is completed by
  /// locating the slot by id in [NetworkConnectionsService.reorderConnections]. ⚠️ The callback
  /// call is `onReorderItem` (not the abandoned `onReorder`): the newIndex it gives has been
  /// converted according to "remove first and then insert", here **cannot be -1**, otherwise
  /// dragging from bottom to top will be offset by one position.
  Future<void> _onReorderConnections(int oldIndex, int newIndex) async {
    if (oldIndex == newIndex) return;
    final list = List<NetworkConnectionModel>.of(_connections);
    if (oldIndex < 0 || oldIndex >= list.length) return;
    final moved = list.removeAt(oldIndex);
    list.insert(newIndex.clamp(0, list.length), moved);
    if (!mounted) return;
    setState(() => _connections = list);
    await NetworkConnectionsService.reorderConnections(list);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppBar(
        leading: const CircledBackButton(),
        title: Text(
          L10n.of(context).ui_network,
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        actions: [
          IconButton(
            icon: const Icon(Broken.add),
            tooltip: L10n.of(context).msg3358aa10,
            onPressed: () async {
              await Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => NetworkConnectionWizardScreen(onNavigateTab: widget.onNavigateTab)),
              );
              _loadConnections();
            },
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _connections.isEmpty
              ? Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Broken.wifi, size: 64, color: theme.colorScheme.onSurface.withValues(alpha: 0.15)),
                      const SizedBox(height: 20),
                      Text(
                        L10n.of(context).msgc9c900d0,
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        L10n.of(context).ftpsftpwebdavsmb1,
                        style: TextStyle(
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                          fontSize: 14,
                        ),
                      ),
                      const SizedBox(height: 24),
                      ElevatedButton.icon(
                        onPressed: () async {
                          await Navigator.push(
                            context,
                            MaterialPageRoute(builder: (_) => NetworkConnectionWizardScreen(onNavigateTab: widget.onNavigateTab)),
                          );
                          _loadConnections();
                        },
                        icon: const Icon(Broken.add),
                        label: Text(L10n.of(context).msg3358aa10),
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        ),
                      ),
                    ],
                  ),
                )
              : ReorderableListView.builder(
                  physics: const BouncingScrollPhysics(),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16.0,
                    vertical: 8.0,
                  ),
                  itemCount: _connections.length,
                  // Long press the card to drag up and down to sort (the card itself does not have a long press menu, so there is no conflict).
                  onReorderItem: _onReorderConnections,
                  // When there are less than two lines, dragging has no meaning and no sorting prompt will be displayed to avoid an extra line.
                  header: _connections.length < 2
                      ? null
                      : Padding(
                          padding: const EdgeInsets.fromLTRB(4, 0, 4, 2),
                          child: Text(
                            L10n.of(context).ui_connection_reorder_hint,
                            style: TextStyle(
                              fontSize: 12,
                              color: theme.colorScheme.onSurface.withValues(
                                alpha: 0.45,
                              ),
                            ),
                          ),
                        ),
                  itemBuilder: (context, index) {
                    final conn = _connections[index];
                    final color = _getColorForType(conn.type);
                    final iconData = _getIconForType(conn.type);

                    return Card(
                      // Drag sorting requires that each item has a stable and unique key: the connection id is constant.
                      key: ValueKey('conn_${conn.id}'),
                      margin: const EdgeInsets.only(bottom: 10),
                      elevation: 0,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                      color: isDark ? const Color(0xFF1E1E2A) : Colors.white,
                      child: ListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                        leading: Container(
                          width: 48,
                          height: 48,
                          decoration: BoxDecoration(
                            color: color.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(iconData, color: color, size: 24),
                        ),
                        // Name takes up entire row width: action button moved to button row below text,
                        // No longer squeezed and truncated by trailing (v3.8.8 feedback: address is truncated,
                        // The title should be arranged vertically (one word per line).
                        title: Text(
                          conn.name,
                          style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Padding(
                          padding: const EdgeInsets.only(top: 4),
                          // The first line of text: protocol type + address, the entire width of the line is displayed in full.
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${conn.type} · ${conn.host}:${conn.port}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 6),
                              // Second row: Action buttons (Desktop shortcut/Automation/Edit/Delete).
                              // Buttons no longer occupy the title row width, and the default 48px touch hotspot is restored.
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    tooltip: L10n.of(context).remote_shortcut_pin_title,
                                    icon: Icon(Icons.add_to_home_screen_rounded, size: 18, color: theme.colorScheme.secondary),
                                    onPressed: () async {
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
                                  IconButton(
                                    tooltip: L10n.of(context).remote_intent_dialog_title,
                                    icon: Icon(Icons.bolt_rounded, size: 18, color: theme.colorScheme.primary),
                                    onPressed: () => showRemoteIntentHelpDialog(context, conn),
                                  ),
                                  IconButton(
                                    icon: Icon(Broken.edit, size: 18, color: theme.colorScheme.primary),
                                    onPressed: () async {
                                      // The password is visible on the editing page. Verify it first when remote protection is turned on and not unlocked PIN
                                      if (!await RemoteGuardService.guard(context)) return;
                                      await Navigator.push(
                                        context,
                                        MaterialPageRoute(
                                          builder: (_) => NetworkConnectionWizardScreen(existingConnection: conn),
                                        ),
                                      );
                                      _loadConnections();
                                    },
                                  ),
                                  IconButton(
                                    icon: const Icon(Broken.trash, size: 18, color: Colors.red),
                                    onPressed: () => _deleteConnection(conn),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        onTap: () async {
                          final provider = context.read<FileManagerProvider>();
                          // When remote protection is turned on and not unlocked, verify PIN before connecting
                          if (!await RemoteGuardService.guard(context)) return;
                          final client = FileManagerProvider.createRemoteClient(conn);
                          try {
                            await client.connect();
                            if (context.mounted) {
                              provider.openRemoteTab(client, conn);
                              // Notify the homepage to switch to the browsing page and close the current page
                              widget.onNavigateTab?.call(1);
                              Navigator.pop(context);
                            }
                          } catch (e) {
                            if (context.mounted) {
                              final l10n = L10n.of(context);
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(l10n.e13(e.toString())),
                                  backgroundColor: Colors.redAccent,
                                ),
                              );
                            }
                          }
                        },
                      ),
                    );
                  },
                ),
    );
  }
}
