import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/icon_fonts/broken_icons.dart';
import '../../providers/file_manager_provider.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../screens/about_screen.dart';
import '../screens/ftp_server_screen.dart';
import '../screens/more_settings_screen.dart';
import '../screens/network_connection_wizard_screen.dart';
import '../screens/qr_scanner_screen.dart';
import '../screens/quick_transfer_screen.dart';
import '../screens/recycle_bin_screen.dart';
import '../screens/vault_lock_screen.dart';
import '../screens/wake_on_lan_screen.dart';
import '../screens/web_sharing_screen.dart';

import 'favorites_sheet.dart';

/// Global search for the "Function Entry" group. Group header reuses existing l10n (see
/// [FeatureSearchIndex.groupTitle]).
enum FeatureSearchGroup { quick, tools, nav }

/// A "function entry" that can be hit by global search.
///
/// Unlike the file search results, the function entry does not rely on the file system: it collects
/// the existing entries in the "Settings Page/Left Drawer/Right Drawer" into a searchable list, and
/// directly opens the corresponding page or performs an action after hitting it.
///
/// ⚠️ Maintenance agreement: When adding **entry-level** functions to the left and right drawers or
/// settings pages in the future, add an entry in [FeatureSearchIndex.build] simultaneously,
/// otherwise it will not be found in the global search. (The switches inside the settings page do
/// not need to be registered one by one - the "Search in Settings" of global search will hand over
/// the entire query to the settings page's own filtering logic, covering all secondary page
/// entries.)
class FeatureSearchEntry {
  const FeatureSearchEntry({
    required this.group,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.keywords,
    required this.onOpen,
  });

  final FeatureSearchGroup group;

  final IconData icon;

  /// Display title (localized).
  final String title;

  /// Display subtitle (localized, can be empty string).
  final String subtitle;

  /// Additional matching keywords: lowercase, space separated, mixed Chinese and English.
  ///
  /// The title itself has been localized and can hit the current language; keywords are only used
  /// to complete "synonyms/English names". For example, entering "refresh/refresh/reload" can hit
  /// the same entry.
  final String keywords;

  /// Execute after hit: first close the search page (`navigator.popUntil` return to the homepage),
  /// then open the target page or trigger an action.
  ///
  /// ⚠️ `context` will become invalid after pop (the search page is disposed), so the
  /// implementation must first remove the provider and other dependencies, and then pop.
  final void Function(BuildContext context, NavigatorState navigator) onOpen;

  /// Whether the query is hit (case insensitive, `queryLower` must be converted to lower case).
  bool matches(String queryLower) {
    if (queryLower.isEmpty) return false;
    if (title.toLowerCase().contains(queryLower)) return true;
    if (subtitle.toLowerCase().contains(queryLower)) return true;
    return keywords.contains(queryLower);
  }
}

/// Function entry list (for global search).
class FeatureSearchIndex {
  const FeatureSearchIndex._();

  /// Group title (reuse existing l10n, no new copy).
  static String groupTitle(L10n l10n, FeatureSearchGroup group) {
    switch (group) {
      case FeatureSearchGroup.quick:
        return l10n.msg_quick_actions;
      case FeatureSearchGroup.tools:
        return l10n.drawer_tools;
      case FeatureSearchGroup.nav:
        return l10n.ui_search_group_nav;
    }
  }

  /// Construct a list of function entries in the current language.
  ///
  /// The caller should cache the results (this method will create a new closure every time) and do
  /// not call it every frame.
  static List<FeatureSearchEntry> build(BuildContext context) {
    final l10n = L10n.of(context);
    final fileManager = context.read<FileManagerProvider>();

    // Open a full-screen page: first close the search page and return to the home page, and then push.
    void openScreen(NavigatorState nav, Widget screen) {
      nav.popUntil((route) => route.isFirst);
      nav.push(MaterialPageRoute(builder: (_) => screen));
    }

    // Leave it to the homepage to perform shortcut operations (refresh/sort/theme/customize) that "depend on the current browsing page status".
    // home_screen listens to the requestQuickAction channel and reuses its own existing implementation according to the action name.
    // Avoid repeating logic here (otherwise the behavior of both sides will drift).
    void runQuickAction(BuildContext ctx, NavigatorState nav, String action) {
      final provider = ctx.read<FileManagerProvider>();
      nav.popUntil((route) => route.isFirst);
      provider.requestQuickAction(action);
    }

    // Switch the root directory and jump to the browse page (the behavior of aligning the storage volumes in the left drawer).
    void openRootPath(BuildContext ctx, NavigatorState nav, String path) {
      final provider = ctx.read<FileManagerProvider>();
      nav.popUntil((route) => route.isFirst);
      provider.setRootPath(path);
      provider.loadDirectory(path);
      provider.setNavigateToBrowseTab(true);
    }

    return <FeatureSearchEntry>[
      // ============ Quick operations (original drawer on the right; Favorites are now half-screen panels at the bottom) ============
      FeatureSearchEntry(
        group: FeatureSearchGroup.quick,
        icon: Broken.folder_favorite,
        title: l10n.ui_favorites,
        subtitle: l10n.msg_quick_actions,
        keywords: 'favorite bookmark favorites',
        onOpen: (ctx, nav) {
          // First remove the provider (the search page context becomes invalid after pop), then return to the homepage to pop up the bottom panel;
          // After clicking Collection on the panel, rely on the provider channel to switch to the browsing page (consistent with the home page's own implementation).
          final provider = ctx.read<FileManagerProvider>();
          nav.popUntil((route) => route.isFirst);
          Future.delayed(const Duration(milliseconds: 220), () {
            FavoritesSheet.show(
              nav.context,
              provider: provider,
              onNavigateToBrowse: () => provider.setNavigateToBrowseTab(true),
            );
          });
        },
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.quick,
        icon: Broken.refresh,
        title: l10n.msg354c1c9a,
        subtitle: l10n.msg_quick_actions,
        keywords: 'refresh reload rescan',
        onOpen: (ctx, nav) => runQuickAction(ctx, nav, 'refresh'),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.quick,
        icon: Broken.filter_edit,
        title: l10n.msg97301f64,
        subtitle: l10n.msg_quick_actions,
        keywords: 'sort order',
        onOpen: (ctx, nav) => runQuickAction(ctx, nav, 'sort'),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.quick,
        icon: Broken.edit_2,
        title: l10n.msge7d18d73,
        subtitle: l10n.msg_quick_actions,
        keywords: 'customize shortcuts',
        onOpen: (ctx, nav) => runQuickAction(ctx, nav, 'customize'),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.quick,
        icon: Broken.moon,
        title: l10n.ui_dark_mode,
        subtitle: l10n.msg_quick_actions,
        keywords: 'dark mode theme light',
        onOpen: (ctx, nav) => runQuickAction(ctx, nav, 'toggle_theme'),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.quick,
        // The same icon as the top bar (broken line stroke font): single/double windows unified rounded square box (no middle vertical line),
        // The mode difference is expressed by the title copy (target state: single window/dual window).
        icon: Broken.stop,
        title: fileManager.enableSplitScreen
            ? l10n.ui_single_window
            : l10n.ui_dual_window,
        subtitle: l10n.msg_quick_actions,
        keywords: 'split window pane single dual',
        onOpen: (ctx, nav) {
          final provider = ctx.read<FileManagerProvider>();
          nav.popUntil((route) => route.isFirst);
          provider.toggleSplitScreen();
        },
      ),

      // ================= Tools (left drawer) =================
      FeatureSearchEntry(
        group: FeatureSearchGroup.tools,
        icon: Broken.lock,
        title: l10n.msgbb590f19,
        subtitle: l10n.drawer_tools,
        keywords: 'vault lock safe',
        onOpen: (ctx, nav) => openScreen(nav, const VaultLockScreen()),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.tools,
        icon: Broken.electricity,
        title: l10n.wol_title,
        subtitle: l10n.drawer_tools,
        keywords: 'wake on lan wol',
        onOpen: (ctx, nav) => openScreen(nav, const WakeOnLanScreen()),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.tools,
        icon: Broken.send_2,
        title: l10n.quick_transfer,
        subtitle: l10n.drawer_tools,
        keywords: 'quick transfer share',
        onOpen: (ctx, nav) => openScreen(nav, const QuickTransferScreen()),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.tools,
        icon: Broken.scan,
        title: l10n.toolbox_scan,
        subtitle: l10n.drawer_tools,
        keywords: 'scan qr',
        onOpen: (ctx, nav) => openScreen(nav, const QrScannerScreen()),
      ),

      // ================= Navigation (left drawer) =================
      FeatureSearchEntry(
        group: FeatureSearchGroup.nav,
        icon: Broken.folder_open,
        title: l10n.msgd730e478,
        subtitle: l10n.ui_nav,
        keywords: 'root filesystem dev proc',
        onOpen: (ctx, nav) => openRootPath(ctx, nav, '/'),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.nav,
        icon: Broken.trash,
        title: l10n.ui_recycle_bin,
        subtitle: l10n.ui_nav,
        keywords: 'recycle trash bin',
        onOpen: (ctx, nav) => openScreen(nav, const RecycleBinScreen()),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.nav,
        icon: Broken.wifi,
        title: l10n.ftp2,
        subtitle: l10n.ui_nav,
        keywords: 'ftp server',
        onOpen: (ctx, nav) => openScreen(nav, const FtpServerScreen()),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.nav,
        icon: Icons.language_rounded,
        title: l10n.ui_web_share,
        subtitle: l10n.ui_nav,
        keywords: 'web share http webdav',
        onOpen: (ctx, nav) => openScreen(nav, const WebSharingScreen()),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.nav,
        icon: Icons.add_link_rounded,
        title: l10n.msg41e625d1,
        subtitle: l10n.ui_nav,
        keywords:
            'add connection smb sftp ftp webdav nas',
        onOpen: (ctx, nav) =>
            openScreen(nav, const NetworkConnectionWizardScreen()),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.nav,
        icon: Broken.setting_2,
        title: l10n.ui_personalize_settings,
        subtitle: l10n.ui_nav,
        keywords: 'settings preference',
        onOpen: (ctx, nav) => openScreen(nav, const MoreSettingsScreen()),
      ),
      FeatureSearchEntry(
        group: FeatureSearchGroup.nav,
        icon: Broken.info_circle,
        title: l10n.z3nf1131,
        subtitle: l10n.ui_nav,
        keywords: 'about version',
        onOpen: (ctx, nav) => openScreen(nav, const AboutZ3nF113Screen()),
      ),
    ];
  }
}
