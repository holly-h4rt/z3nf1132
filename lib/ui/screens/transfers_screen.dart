import 'package:flutter/material.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../l10n/generated/app_localizations.dart';
import 'network_category_screen.dart';
import '../widgets/liquid_pressable.dart';
import 'ftp_server_screen.dart';
import 'web_sharing_screen.dart';
import 'quick_transfer_screen.dart';

/// Transfer page: Aggregates the "Remote/FTP Sharing/Web Sharing/Quick Transfer" entries in list
/// form. The UI style is consistent with the ToolboxScreen. Entry/exit animations are uniformly
/// controlled by the caller.
class TransfersScreen extends StatelessWidget {
  /// After the sub-page (such as network) is successfully connected, the callback of switching the
  /// bottom tab of the home page is notified.
  final Function(int)? onNavigateTab;

  const TransfersScreen({super.key, this.onNavigateTab});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);

    final items = <_TransferItem>[
      _TransferItem(
        icon: Broken.cloud_connection,
        title: l10n.cat_network,
        color: Colors.cyan.shade600,
        buildPage: () => NetworkCategoryScreen(
          onNavigateTab: onNavigateTab,
        ),
      ),
      _TransferItem(
        icon: Icons.swap_horizontal_circle_rounded,
        title: l10n.ftp,
        color: Colors.amber.shade700,
        buildPage: () => const FtpServerScreen(),
      ),
      _TransferItem(
        icon: Icons.language_rounded,
        title: l10n.web,
        color: Colors.indigo.shade400,
        buildPage: () => const WebSharingScreen(),
      ),
      _TransferItem(
        icon: Broken.send_2,
        title: l10n.quick_transfer,
        color: Colors.blue,
        buildPage: () => const QuickTransferScreen(),
      ),
    ];

    return Scaffold(
      backgroundColor: Colors.transparent,
      // Note (do not delete): You must turn off **Scaffold's own** primary - only set it for the following AppBar
      // primary: false is **invalid**.
      // What is read here is Scaffold.primary (default true). This page is located within HomeScreen's IndexedStack,
      // The status bar safe area has been consumed by the HomeScreen top bar; if it is added again here, the Material of AppBar will
      // The height of the status bar is paved with a surface-colored background bar - that is, "the layer where the browsing page is more than the category page."
      // It has nothing to do with the tab bar display or multi-tab switch.
      primary: false,
      appBar: AppBar(
        primary: false,
        automaticallyImplyLeading: false,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        toolbarHeight: 0,
        actions: const [SizedBox.shrink()],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // The page title has been moved up to the full screen header of home_screen (circle return + title),
          // There is no need to repeat the rendering here; the top distance of the list is aligned to the setting page (8 → 16).
          Expanded(
            child: ListView.builder(
              // After extendBody, the bottom column is suspended above the content: the bottom blank = the total height of the bottom column.
              padding: EdgeInsets.fromLTRB(
                16,
                16,
                16,
                MediaQuery.paddingOf(context).bottom + 16,
              ),
              itemCount: items.length,
              itemBuilder: (context, index) {
                final item = items[index];
                return Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  // It will bulge slightly when pressed (the same set of springs as the bottom rail), and it will rebound when you release it;
                  // By wrapping it in the card itself rather than outside the Padding, the zoom center is placed at the visual center.
                  child: LiquidPressable(
                    pressScale: 1.02,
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
                      onTap: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(builder: (_) => item.buildPage()),
                        );
                      },
                    ),
                  ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _TransferItem {
  final IconData icon;
  final String title;
  final Color color;
  final Widget Function() buildPage;

  const _TransferItem({
    required this.icon,
    required this.title,
    required this.color,
    required this.buildPage,
  });
}
