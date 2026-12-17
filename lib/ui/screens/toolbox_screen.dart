import 'package:flutter/material.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../l10n/generated/app_localizations.dart';
import 'vault_lock_screen.dart';
import 'wake_on_lan_screen.dart';
import 'qr_scanner_screen.dart';
import 'text_editor_screen.dart';

/// Toolbox page: Aggregate the "Private Safe/Wake on LAN/Scan QR Code/Text Editor" entries in a
/// list, click to enter the corresponding page. The animation of entering/exiting this page is
/// uniformly controlled by the caller (grid/drawer) and is consistent with the behavior of
/// sub-pages in other categories of the category page.
class ToolboxScreen extends StatelessWidget {
  const ToolboxScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);

    final items = <_ToolboxItem>[
      _ToolboxItem(
        icon: Broken.security_safe,
        title: l10n.msgbb590f19,
        color: Colors.orange.shade700,
        buildPage: () => const VaultLockScreen(),
      ),
      _ToolboxItem(
        icon: Broken.electricity,
        title: l10n.wol_title,
        color: Colors.green,
        buildPage: () => const WakeOnLanScreen(),
      ),
      _ToolboxItem(
        icon: Broken.scan,
        title: l10n.toolbox_scan,
        color: Colors.teal,
        buildPage: () => const QrScannerScreen(),
      ),
      _ToolboxItem(
        icon: Broken.document_text,
        title: l10n.toolbox_text_editor,
        color: Colors.blue,
        onTap: () {
          // Open an empty text editor directly; when you need to open an existing file, use "Import text file" in the upper right corner of the editor
          Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const TextEditorScreen()),
          );
        },
      ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.cat_toolbox),
      ),
      body: ListView.builder(
        padding: const EdgeInsets.all(16),
        itemCount: items.length,
        itemBuilder: (context, index) {
          final item = items[index];
          return Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Container(
              decoration: BoxDecoration(
                border: Border.all(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.18),
                  width: 1,
                ),
                borderRadius: BorderRadius.circular(12),
              ),
              child: ListTile(
                leading: Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: item.color.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(item.icon, color: item.color, size: 24),
                ),
                title: Text(item.title),
                trailing: Icon(
                  Icons.chevron_right,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                ),
                onTap: item.onTap ??
                    () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => item.buildPage!()),
                      );
                    },
              ),
            ),
          );
        },
      ),
    );
  }
}

class _ToolboxItem {
  final IconData icon;
  final String title;
  final Color color;
  final Widget Function()? buildPage;
  final VoidCallback? onTap;

  const _ToolboxItem({
    required this.icon,
    required this.title,
    required this.color,
    this.buildPage,
    this.onTap,
  });
}
