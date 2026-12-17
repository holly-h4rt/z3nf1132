import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/file_manager_provider.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../core/utils.dart';
import '../widgets/quick_categories_grid.dart';
import '../widgets/nav_bar_settings_sheet.dart';
import '../widgets/persistent_nav_bar_scope.dart';
import '../../services/preferences_service.dart';
import '../../services/heif_image_provider.dart';
import '../../services/cache_clean_service.dart';
import '../../services/app_manager_service.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'internal_file_picker_screen.dart';
import 'backup_settings_screen.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../../../main.dart';
import '../../services/root_shizuku_service.dart';
import '../../services/virus_total_service.dart';
import 'virus_total_settings_screen.dart';
import 'security_settings_screen.dart';
import 'category_settings_screen.dart';
import 'browse_settings_screen.dart';
import 'debug_log_screen.dart';
import '../widgets/circled_back_button.dart';

class MoreSettingsScreen extends StatefulWidget {
  /// Whether to render as an **embedded page** of the homepage IndexedStack (the 4th item in the
  /// bottom navigation).
  ///
  /// - `false` (default): full-screen routing page, with return arrow (take this path in the drawer "Personalization").
  /// - `true`: embedded page - non-search state **does not display the return arrow** (there is no route to pop, the arrow will be wrong
  /// Pop out the entire homepage), and must be `Scaffold.primary: false` + `AppBar.primary: false`:
  /// The top bar of the homepage is in `Scaffold.body`, the body does not remove the status bar padding, and the inner AppBar remains
  /// `primary` will take up the height of the status bar again and lay it out as a surface color background strip (iron rule of the project).
  const MoreSettingsScreen({
    super.key,
    this.embedded = false,
    this.initialQuery,
    this.searchRequestId = 0,
    this.onSearchActiveChanged,
  });

  final bool embedded;

  /// Report the "search status" to the host in embedded mode: pressing return during search only
  /// exits the search, and the host should not trigger "press again to exit" (onPopInvoked of
  /// nested PopScope will be called in full).
  final ValueChanged<bool>? onSearchActiveChanged;

  /// The initial query term injected by the global search "Search in Settings" (null / empty string
  /// = do not enter the search state).
  ///
  /// The settings page itself **no longer provides a search entry** (v2.1.7 removed the AppBar
  /// search button): the search is unified through global search, and the query words are injected
  /// into this page for filtering after hits - so that "switches in each secondary page of the
  /// settings page" can also be searched, without having to manually maintain a search index for
  /// hundreds of entries.
  final String? initialQuery;

  /// External search request sequence number: **Increments with each request**. Based on this, it
  /// is judged that "even if the query terms are the same as last time, the search state must be
  /// re-entered" (the user may have manually exited the search).
  final int searchRequestId;

  @override
  State<MoreSettingsScreen> createState() => _MoreSettingsScreenState();
}

class _MoreSettingsScreenState extends State<MoreSettingsScreen> {
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';
  bool _isSearching = false;

  /// Uniformly switch the search state: synchronously report to the host in embedded mode to avoid
  /// the return key being processed twice by home_screen.
  void _setSearching(bool value) {
    if (_isSearching != value) {
      widget.onSearchActiveChanged?.call(value);
    }
    setState(() {
      _isSearching = value;
    });
  }

  @override
  void initState() {
    super.initState();
    _applyExternalQuery();
    _loadShizukuStatus();
  }

  // —— Root/Shizuku availability (original APK installation subpage logic will be migrated with it) ——
  // Determines whether the "Silent Install" switch in the search state can be enabled, the same determination as the "General Settings" subpage.
  RootShizukuStatus? _shizukuStatus;

  Future<void> _loadShizukuStatus() async {
    final status = await RootShizukuService.checkStatus();
    if (mounted) setState(() => _shizukuStatus = status);
  }

  bool get _canSilentInstall {
    final s = _shizukuStatus;
    if (s == null) return false;
    return s.isRootAvailable || (s.isShizukuAvailable && s.shizukuPermissionGranted);
  }

  @override
  void didUpdateWidget(covariant MoreSettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // If the request sequence number changes, it will be re-applied (if the query words are the same, the search state will be re-entered).
    if (widget.searchRequestId != oldWidget.searchRequestId) {
      _applyExternalQuery();
    }
  }

  /// Apply query words injected by global search: enter the search state and filter out matching
  /// setting items.
  ///
  /// Not setState here - direct assignment of fields will take effect in this build; setState is
  /// not allowed in [initState] either. (onSearchActiveChanged just lets the host record the
  /// status, the host should not rebuild at this time.)
  void _applyExternalQuery() {
    final query = widget.initialQuery;
    if (query == null || query.isEmpty) return;
    _searchQuery = query;
    _searchController.text = query;
    _isSearching = true;
    widget.onSearchActiveChanged?.call(true);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  bool _shouldShow(String title, String subtitle) {
    if (_searchQuery.isEmpty) return true;
    final query = _searchQuery.toLowerCase();
    return title.toLowerCase().contains(query) || subtitle.toLowerCase().contains(query);
  }

  bool _shouldShowHeader(List<bool> visibilities) {
    if (_searchQuery.isEmpty) return true;
    return visibilities.contains(true);
  }

  // The copy text and selection dialog of "Three-dot disable tail information" have been moved to "Browse Page Settings"
  // browse_settings_screen.dart（getTrailingInfoTypeLabel /
  // showTrailingInfoTypePickerDialog), which is reused directly through import.

  Widget _buildCategoryCard(
    BuildContext context,
    ThemeData theme, {
    required IconData icon,
    required String title,
    required String subtitle,
    required Widget targetScreen,
  }) {
    return Card(
      elevation: 0,
      margin: const EdgeInsets.symmetric(vertical: 6),
      color: theme.colorScheme.surface.withValues(alpha: 0.5),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: theme.colorScheme.outline.withValues(alpha: 0.1)),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        leading: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(icon, color: theme.colorScheme.primary, size: 22),
        ),
        title: Text(
          title,
          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 4.0),
          child: Text(
            subtitle,
            style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurface.withValues(alpha: 0.6)),
          ),
        ),
        trailing: Icon(Icons.chevron_right_rounded, color: theme.colorScheme.onSurface.withValues(alpha: 0.4), size: 22),
        onTap: () {
          Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => targetScreen),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fileManager = context.watch<FileManagerProvider>();

    // ===== Global search filtering (v2.2 settings page reorganization) =====
    // The setting items have been reset according to the four sub-pages (areas) of "General/Category Page/Browse Page/Navigation Bar and Bottom Bar"
    // Grouping, the search state follows the old mode: the hit items are displayed tiled inline, and subtitles are added according to the new grouping.
    // The prefs key / provider read and write of each entry remain unchanged, only the group ownership is adjusted here.
    final languageVis = _shouldShow(L10n.of(context).ui_language, _getCurrentLocaleName(context, PreferencesService.getAppLocale()));
    final defaultBrowseVis = _shouldShow(L10n.of(context).msga432d127, L10n.of(context).msge1157984);
    final swipeModeVis = _shouldShow(L10n.of(context).msgd48a082d, L10n.of(context).msgae1854a2);
    final rememberLastFolderVis = _shouldShow(L10n.of(context).msg59c7debc, L10n.of(context).msgd1591ba4);
    final use24HourVis = _shouldShow(L10n.of(context).ui_use_24h_format, L10n.of(context).ampm24);
    final hideTimeDateVis = _shouldShow(L10n.of(context).msg25ee6612, L10n.of(context).msg337359a6);
    final mediaPreviewsVis = _shouldShow(L10n.of(context).ui_show_media_previews, L10n.of(context).msg57736228);
    final skipDialogVis = _shouldShow(L10n.of(context).msg6fdc09ac, L10n.of(context).msg0a4b0442);
    final resetViewersVis = _shouldShow(L10n.of(context).ui_reset_default_viewers, L10n.of(context).msg50923c95);

    // —— APK Installation (the original independent sub-page is moved to "General Settings", and the search status is classified into the general group)——
    // In addition to their respective titles, the matching string is combined with the group name "APK Installation Settings": directly searching for the group name can also bring out the entire group of entries.
    final apkGroupTitle = L10n.of(context).vt_install_settings_title;
    final silentInstallVis = _shouldShow(L10n.of(context).vt_silent_install, apkGroupTitle);
    final keepApkVis = _shouldShow(L10n.of(context).vt_keep_apk, apkGroupTitle);
    final securityScanVis = _shouldShow(L10n.of(context).vt_settings_title, apkGroupTitle);
    final apkOpenModeVis = _shouldShow(L10n.of(context).apk_open_mode_title, apkGroupTitle);
    final transferModeVis = _shouldShow(L10n.of(context).transfer_mode_title, L10n.of(context).transfer_mode_desc);

    final accentColorVis = _shouldShow(L10n.of(context).msg1b9633fe, _getAccentColorLabel(context, fileManager.accentColorOption));
    final folderIconVis = _shouldShow(L10n.of(context).msg64db4c2d, _getFolderIconLabel(context, fileManager.folderIconOption));
    final amoledVis = _shouldShow(L10n.of(context).amoled1, L10n.of(context).amoled2);
    final appIconVis = _shouldShow(L10n.of(context).ui_app_icon, _getAppIconLabel(context, fileManager.activeAppIcon));
    final typographyVis = _shouldShow(L10n.of(context).msg5228b59f, _getFontFamilyLabel(context, fileManager.fontFamilyOption));

    // —— General Settings: Language / Theme Appearance / General Behavior / Time and Date / Media and Default Actions / APK Installation ——
    final generalGroupList = [
      languageVis,
      defaultBrowseVis,
      swipeModeVis,
      rememberLastFolderVis,
      use24HourVis || hideTimeDateVis,
      accentColorVis,
      folderIconVis,
      amoledVis,
      appIconVis,
      typographyVis,
      mediaPreviewsVis,
      skipDialogVis,
      resetViewersVis,
      silentInstallVis,
      keepApkVis,
      securityScanVis,
      apkOpenModeVis,
      transferModeVis,
    ];

    // ——Category page settings: Home screen customization——
    final customizeShortcutsVis = _shouldShow(L10n.of(context).msge7d18d73, L10n.of(context).msg036fe6a4);
    final categoryGroupList = [customizeShortcutsVis];

    // —— Browse page settings: file browser and navigation + list and layout style ——
    final showAddressBarVis = _shouldShow(L10n.of(context).msg26e4c5d6, L10n.of(context).windows1);
    final showFloatingVis = _shouldShow(L10n.of(context).ui_show_action_bar, L10n.of(context).msg11b1ec65);
    final showHiddenVis = _shouldShow(L10n.of(context).msg124d9054, L10n.of(context).msg7e7765b6);
    final autoOpenCreatedVis = _shouldShow(L10n.of(context).auto_open_created_folder, L10n.of(context).auto_open_created_folder_desc);
    final highlightFolderVis = _shouldShow(L10n.of(context).msgd33e3082, L10n.of(context).msgdd69671b);
    final multipleTabsVis = _shouldShow(L10n.of(context).ui_enable_multi_tabs, L10n.of(context).msg4b0a7063);
    final splitScreenVis = _shouldShow(L10n.of(context).ui_enable_split_screen, L10n.of(context).msgf04ac00d);
    final dragDropVis = _shouldShow(L10n.of(context).ui_enable_drag_drop, L10n.of(context).msgad54815d);
    final confirmDragVis = fileManager.enableDragDrop && _shouldShow(L10n.of(context).ui_confirm_drag_drop, L10n.of(context).msg5dff8f2d);
    final folderFileCountVis = _shouldShow(L10n.of(context).msg86f3d70f, L10n.of(context).msg40e9c325);
    final folderContentsVis = _shouldShow(L10n.of(context).ui_show_folder_contents_count, L10n.of(context).msga517863e);
    final folderSizesVis = _shouldShow(L10n.of(context).ui_show_folder_size, L10n.of(context).msg59a24fcb);
    final adaptiveNamesVis = _shouldShow(L10n.of(context).ui_adaptive_multiline_names, L10n.of(context).msg1eda8a50);
    final hideActionButtonsVis = _shouldShow(L10n.of(context).ui_show_action_menu_buttons, L10n.of(context).ui_action_menu_subtitle);

    final browseGroupList = [
      showAddressBarVis,
      showFloatingVis,
      showHiddenVis,
      autoOpenCreatedVis,
      highlightFolderVis,
      multipleTabsVis,
      splitScreenVis,
      dragDropVis,
      confirmDragVis,
      folderFileCountVis,
      folderContentsVis,
      folderSizesVis,
      adaptiveNamesVis,
      hideActionButtonsVis,
    ];

    // ——Navigation bar and bottom bar: panel entrance + three switches merged into the panel (hide navigation label /
    // Hide Android navigation bar/hide action bar text). "Hide navigation label" is consistent with the old version.
    // It does not participate in filtering and is always displayed, so the true placeholder is used to ensure that the visibility of the group title is judged correctly.
    // The entrance title has been changed to "Navigation Bar Settings" (issue #42), and the titles used for filtering must be synchronized.
    // Otherwise, searching for "Navigation Bar" in the settings will not match this item.
    final navBarVis = _shouldShow(L10n.of(context).ui_nav_bar_settings, L10n.of(context).msg309e2a28);
    final hideNavBarVis = _shouldShow(L10n.of(context).msga1fbf3c6, L10n.of(context).msg02dddc02);
    final hideActionTextVis = _shouldShow(L10n.of(context).ui_hide_action_text, L10n.of(context).msg9b7639ac);
    final navGroupList = [navBarVis, true, hideNavBarVis, hideActionTextVis];

    final hasAnyMatch = generalGroupList.contains(true) ||
        categoryGroupList.contains(true) ||
        browseGroupList.contains(true) ||
        navGroupList.contains(true);

    return PopScope(
      canPop: !_isSearching,
      onPopInvoked: (didPop) {
        if (didPop) return;
        if (_isSearching) {
          _searchQuery = '';
          _searchController.clear();
          _setSearching(false);
        }
      },
      child: Scaffold(
        // When embedding, the status bar padding cannot be included (the top bar of the homepage is in the body), otherwise there will be an extra background strip at the top.
        primary: !widget.embedded,
        appBar: AppBar(
          // Same as above: AppBar.primary is true, the toolbar will be wrapped in SafeArea, and the height of the status bar will be added.
          primary: !widget.embedded,
          // Inline page alignment transfer page style: the title is rendered by large characters in the body, the AppBar shrinks to 0 height and goes to the bottom
          // color, otherwise there will be an extra surface color background band at the top, and the title font size/position will be inconsistent with other pages.
          // The search state still requires a complete AppBar (input box + exit button), so it only shrinks when "embedded and not searching".
          toolbarHeight: (widget.embedded && !_isSearching) ? 0 : null,
          backgroundColor: widget.embedded ? Colors.transparent : null,
          surfaceTintColor: widget.embedded ? Colors.transparent : null,
          scrolledUnderElevation: widget.embedded ? 0 : null,
          // There is no pop-able route for embedded pages. Disable the automatic return arrow to avoid accidentally popping the entire homepage.
          automaticallyImplyLeading: false,
          title: _isSearching
              ? TextField(
                  controller: _searchController,
                  autofocus: true,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                  decoration: InputDecoration(
                    hintText: L10n.of(context).msgead3e5c5,
                    border: InputBorder.none,
                    hintStyle: TextStyle(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                    ),
                  ),
                  onChanged: (val) {
                    setState(() {
                      _searchQuery = val;
                    });
                  },
                )
              : Text(L10n.of(context).ui_personalize_settings),
          // Inline page (page 4): Hidden return arrow in non-search state (nowhere to return to); retained in search state,
          // Use it to exit search. The auto-return arrow is explicitly turned off above.
          leading: (widget.embedded && !_isSearching)
              ? null
              : IconButton(
                  icon: const Icon(Broken.arrow_left),
                  onPressed: () {
                    if (_isSearching) {
                      _searchQuery = '';
                      _searchController.clear();
                      _setSearching(false);
                    } else {
                      Navigator.pop(context);
                    }
                  },
                ),
          // Note: The "Enter Search" button is no longer provided here** (removed since v2.1.7).
          // The search is uniformly initiated by global search (hit the settings item → "Search in settings" → via initialQuery
          // Inject into this page) to avoid two sets of search entrances; only the "Close Filtering" button in the search state is retained here.
          actions: [
            if (_isSearching)
              IconButton(
                icon: const Icon(Icons.clear_rounded),
                tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                onPressed: () {
                  setState(() {
                    _searchController.clear();
                    _searchQuery = '';
                  });
                  _setSearching(false);
                },
              ),
          ],
        ),
        body: SafeArea(
          // When embedded in the 4th tab, **do not eat the bottom safe area**: HomeScreen has extendBody turned on.
          // What we get here is the "total height of the bottom column" (about 80dp). If it is eaten by default, the list will be in 4-tab
          // The upper edge is cut off with a knife, and the card border is drawn close to the capsule to form a half square - what the user sees is
          // "Multi-level nesting of navigation bar". Instead, let the list pass behind the bottom column, and leave the bottom blank by
          // ListView's padding (paddingOf.bottom + 16) is responsible for it and is consistent with the browsing page.
          bottom: !widget.embedded,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // The inline page (page 4) headline has been moved up to the full-screen header of home_screen
              // (Circle return + title), no repeated rendering here (search state is not affected).
              Expanded(
                child: ListView(
            physics: const BouncingScrollPhysics(),
            padding: EdgeInsets.only(top: 16, left: 16, right: 16, bottom: MediaQuery.paddingOf(context).bottom + 16),
            // ↑ paddingOf (subscribe by aspect): Integer MediaQuery.of will subscribe to the entire MediaQueryData,
            // During the keyboard Insets animation, this page (the IndexedStack resident tab) will rebuild all settings cards every frame.
            children: [
              if (_searchQuery.isEmpty) ...[
                // ===== Master List (v2.2 after reorganization) =====
                // Four partitioned entrances + top floor entrance left as is. Original "Language" "Appearance and Theme"
                // "File Browser Options", "List and Layout Styles" and "Media Preferences" independent entrances are all merged
                // The first three sub-pages; "General and Behavior" are canceled (all items are diverted to General/Category Page/Browse Page/
                // Navigation bar and bottom bar).
                // The top-level entrance of "APK Installation Settings" has been moved to the "General Settings" novice organ group (main list
                // (reduced from 8 entries to 7), the four setting items and the prefs read and write logic are migrated as they are.
                _buildCategoryCard(
                  context,
                  theme,
                  icon: Broken.setting_2,
                  title: L10n.of(context).ui_settings_general,
                  subtitle: L10n.of(context).ui_settings_general_desc,
                  targetScreen: const GeneralSettingsScreen(),
                ),
                _buildCategoryCard(
                  context,
                  theme,
                  icon: Broken.category,
                  title: L10n.of(context).ui_settings_category_page,
                  subtitle: L10n.of(context).ui_settings_category_page_desc,
                  targetScreen: const CategorySettingsScreen(),
                ),
                _buildCategoryCard(
                  context,
                  theme,
                  icon: Broken.folder_open,
                  title: L10n.of(context).ui_settings_browse_page,
                  subtitle: L10n.of(context).ui_settings_browse_page_desc,
                  targetScreen: const BrowseSettingsScreen(),
                ),
                SettingsTile(
                  icon: Broken.menu,
                  // Top-level "Navigation Bar Settings" entrance: directly open the unified settings panel
                  // (NavBarSettingsSheet), the panel contains display/position/opacity/resident Tab
                  // With three migrated text/label switches.
                  title: L10n.of(context).ui_settings_nav_and_bar,
                  // The subtitle expresses "on/off" and "position" at the same time: when closing, the common "off/off" is reused.
                  // Copy(crypt_filename_enc_off, unrelated to its crypt purpose) to avoid adding new keys for 10 languages.
                  subtitle: !fileManager.bottomNavBarEnabled
                      ? L10n.of(context).crypt_filename_enc_off
                      : (fileManager.showBottomActionBar
                          ? L10n.of(context).msg8c414b06
                          : L10n.of(context).msge34c23ff),
                  trailing: Icon(Icons.chevron_right_rounded, color: theme.colorScheme.onSurface.withValues(alpha: 0.4)),
                  onTap: () => NavBarSettingsSheet.show(context),
                ),
                // (The original "File Operation and Viewer" subpage has been removed: the only remaining item is "Delete File Confirmation"
                // Migrate "General Settings → Media and Default Actions", see GeneralSettingsScreen.
                // The original "APK Installation" top-level entrance has been moved to the "General Settings → APK Installation" accordion group.)
                SettingsTile(
                  icon: Broken.lock,
                  title: L10n.of(context).ui_security_settings,
                  subtitle: L10n.of(context).security_settings_subtitle,
                  trailing: Icon(Icons.chevron_right_rounded, color: theme.colorScheme.onSurface.withValues(alpha: 0.4)),
                  onTap: () => SecuritySettingsScreen.show(context),
                ),
                SettingsTile(
                  icon: Broken.refresh_circle,
                  title: L10n.of(context).msgb4fbc92c,
                  subtitle: L10n.of(context).msg9edfaff3,
                  trailing: Icon(Icons.chevron_right_rounded, color: theme.colorScheme.onSurface.withValues(alpha: 0.4)),
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BackupSettingsScreen())),
                ),
              ] else ...[
                if (!hasAnyMatch) ...[
                  const SizedBox(height: 60),
                  Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(20),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.primary.withValues(alpha: 0.08),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            Broken.search_normal,
                            size: 40,
                            color: theme.colorScheme.primary,
                          ),
                        ),
                        const SizedBox(height: 20),
                        Text(
                          L10n.of(context).ui_no_settings_found,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          L10n.of(context).msg99c9cc56,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
                          ),
                        ),
                      ],
                    ),
                  ),
                ] else ...[
                  // ===== Search status group 1: General settings =====
                  // (The original "General and Behavior" + "Appearance and Theme" + "Media and Default Actions" are merged)
                  if (_shouldShowHeader(generalGroupList)) ...[
                    _buildSectionHeader(theme, L10n.of(context).ui_settings_general),
                    if (languageVis)
                      SettingsTile(
                        icon: Broken.language_circle,
                        title: L10n.of(context).ui_language,
                        subtitle: _getCurrentLocaleName(context, PreferencesService.getAppLocale()),
                        onTap: () => _showLanguagePickerDialog(context),
                      ),
                    if (defaultBrowseVis)
                      SettingsTile(
                        icon: Broken.folder_favorite,
                        title: L10n.of(context).msga432d127,
                        subtitle: fileManager.defaultToBrowseScreen ? L10n.of(context).msg2c8a394a : L10n.of(context).msg226fc6ae,
                        trailing: Icon(Broken.arrow_right_3, size: 18, color: theme.colorScheme.onSurface.withValues(alpha: 0.3)),
                        onTap: () => _showDefaultHomeDialog(context, fileManager),
                      ),
                    if (swipeModeVis)
                      SettingsTile(
                        icon: Broken.arrow_swap,
                        title: L10n.of(context).msgd48a082d,
                        subtitle: fileManager.swipeMode == 'single' ? L10n.of(context).msgaac01f32 : L10n.of(context).msgbc9bf336,
                        trailing: Icon(Broken.arrow_right_3, size: 18, color: theme.colorScheme.onSurface.withValues(alpha: 0.3)),
                        onTap: () => _showSwipeModeDialog(context, fileManager),
                      ),
                    if (rememberLastFolderVis)
                      SettingsTile(
                        icon: Broken.folder_open,
                        title: L10n.of(context).msg59c7debc,
                        subtitle: L10n.of(context).msgd1591ba4,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.rememberLastFolder,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleRememberLastFolder(),
                          ),
                        ),
                        onTap: () => fileManager.toggleRememberLastFolder(),
                      ),
                    if (use24HourVis || hideTimeDateVis)
                      SettingsTile(
                        icon: Icons.access_time_rounded,
                        title: L10n.of(context).ui_time_date_format,
                        subtitle: _getTimeDateSubtitle(context, fileManager),
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            // On = show time/date (i.e.!hideTimeAndDate), off = hide
                            value: !fileManager.hideTimeAndDate,
                            activeColor: theme.colorScheme.primary,
                            // The settings panel will only pop up when "On (Display)" is turned on; it will not pop up when turned off.
                            onChanged: (val) {
                              fileManager.setHideTimeAndDate(!val);
                              if (val) {
                                _showTimeDateFormatPicker(
                                  context,
                                  fileManager,
                                  theme,
                                );
                              }
                            },
                          ),
                        ),
                        trailingInteractive: true,
                        onTap: () => _showTimeDateFormatPicker(
                          context,
                          fileManager,
                          theme,
                        ),
                      ),
                    if (accentColorVis)
                      SettingsTile(
                        icon: Broken.colorfilter,
                        title: L10n.of(context).msg1b9633fe,
                        subtitle: _getAccentColorLabel(context, fileManager.accentColorOption),
                        onTap: () => _showThemePickerDialog(context, fileManager, theme),
                      ),
                    if (folderIconVis)
                      SettingsTile(
                        icon: FileUtils.getFolderIcon(fileManager.folderIconOption),
                        title: L10n.of(context).msg64db4c2d,
                        subtitle: _getFolderIconLabel(context, fileManager.folderIconOption),
                        onTap: () => _showFolderIconPickerDialog(context, fileManager, theme),
                      ),
                    if (amoledVis)
                      SettingsTile(
                        icon: Broken.moon,
                        title: L10n.of(context).amoled1,
                        subtitle: L10n.of(context).amoled2,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.amoledMode,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleAmoledMode(),
                          ),
                        ),
                        onTap: () => fileManager.toggleAmoledMode(),
                      ),
                    if (appIconVis)
                      SettingsTile(
                        icon: Broken.category,
                        title: L10n.of(context).ui_app_icon,
                        subtitle: _getAppIconLabel(context, fileManager.activeAppIcon),
                        onTap: () => _showAppIconPickerDialog(context, fileManager, theme),
                      ),
                    if (typographyVis)
                      SettingsTile(
                        icon: Broken.text,
                        title: L10n.of(context).msg5228b59f,
                        subtitle: _getFontFamilyLabel(context, fileManager.fontFamilyOption),
                        onTap: () => _showFontFamilyPickerDialog(context, fileManager, theme),
                      ),
                    if (mediaPreviewsVis)
                      SettingsTile(
                        icon: Broken.image,
                        title: L10n.of(context).ui_show_media_previews,
                        subtitle: L10n.of(context).msg57736228,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.showMediaPreviews,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleMediaPreviews(),
                          ),
                        ),
                        onTap: () => fileManager.toggleMediaPreviews(),
                      ),
                    if (skipDialogVis)
                      SettingsTile(
                        icon: Broken.setting_3,
                        title: L10n.of(context).msg6fdc09ac,
                        subtitle: L10n.of(context).msg0a4b0442,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.skipOpenWithDialog,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleSkipOpenWithDialog(),
                          ),
                        ),
                        onTap: () => fileManager.toggleSkipOpenWithDialog(),
                      ),
                    if (resetViewersVis)
                      SettingsTile(
                        icon: Broken.refresh_2,
                        title: L10n.of(context).ui_reset_default_viewers,
                        subtitle: L10n.of(context).msg50923c95,
                        onTap: () async {
                          await PreferencesService.clearAllDefaultOpenActions();
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(L10n.of(context).msg72b1f919),
                                behavior: SnackBarBehavior.floating,
                              ),
                            );
                          }
                        },
                      ),
                    // —— APK Install four items (the original independent sub-page is moved to the "General Settings" accordion group,
                    // Search state retains inline entries for retrieval; values are read and written directly
                    // PreferencesService shares the same key with the sub-page)——
                    if (silentInstallVis)
                      SettingsTile(
                        icon: Icons.install_mobile_rounded,
                        title: L10n.of(context).vt_silent_install,
                        subtitle: _canSilentInstall ? L10n.of(context).vt_silent_install_ready : L10n.of(context).vt_silent_install_requires,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: PreferencesService.getSilentInstall(),
                            activeColor: theme.colorScheme.primary,
                            // The switch is disabled when Root/Shizuku is not obtained (consistent with the subpage enabled judgment)
                            onChanged: _canSilentInstall
                                ? (val) {
                                    PreferencesService.saveSilentInstall(val);
                                    setState(() {});
                                  }
                                : null,
                          ),
                        ),
                        trailingInteractive: true,
                      ),
                    if (keepApkVis)
                      SettingsTile(
                        icon: Icons.save_alt_rounded,
                        title: L10n.of(context).vt_keep_apk,
                        subtitle: L10n.of(context).vt_keep_apk_desc,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: PreferencesService.getKeepApkAfterInstall(),
                            activeColor: theme.colorScheme.primary,
                            onChanged: (val) {
                              PreferencesService.saveKeepApkAfterInstall(val);
                              setState(() {});
                            },
                          ),
                        ),
                        onTap: () {
                          PreferencesService.saveKeepApkAfterInstall(!PreferencesService.getKeepApkAfterInstall());
                          setState(() {});
                        },
                      ),
                    if (securityScanVis)
                      SettingsTile(
                        icon: Icons.security_rounded,
                        title: L10n.of(context).vt_settings_title,
                        subtitle: L10n.of(context).vt_settings_subtitle,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: PreferencesService.getVirusTotalScanEnabled(),
                            activeColor: theme.colorScheme.primary,
                            onChanged: (val) async {
                              if (val) {
                                // Turn on the switch: Advanced configuration page. After returning, press whether to configure the Key to decide whether to enable it.
                                await _openVirusTotalConfigAndSync(context);
                                if (mounted) setState(() {});
                              } else {
                                // Off switch: only disables scanning, does not clear API Key
                                await PreferencesService.saveVirusTotalScanEnabled(false);
                                if (mounted) setState(() {});
                              }
                            },
                          ),
                        ),
                        trailingInteractive: true,
                        onTap: () async {
                          // Click on the entry body: Enter the configuration page to reconfigure the Key (do not change the switch status)
                          await _openVirusTotalConfigAndSync(context);
                          if (mounted) setState(() {});
                        },
                      ),
                    if (apkOpenModeVis)
                      SettingsTile(
                        icon: Icons.open_in_new_rounded,
                        title: L10n.of(context).apk_open_mode_title,
                        subtitle: L10n.of(context).apk_open_mode_desc,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: PreferencesService.getApkOpenMode() == 'chooser',
                            activeColor: theme.colorScheme.primary,
                            onChanged: (val) {
                              PreferencesService.saveApkOpenMode(val ? 'chooser' : 'builtin');
                              setState(() {});
                            },
                          ),
                        ),
                        onTap: () {
                          PreferencesService.saveApkOpenMode(
                            PreferencesService.getApkOpenMode() == 'chooser' ? 'builtin' : 'chooser',
                          );
                          setState(() {});
                        },
                      ),
                    if (transferModeVis)
                      SettingsTile(
                        icon: Icons.swap_vert_rounded,
                        title: L10n.of(context).transfer_mode_title,
                        subtitle: L10n.of(context).transfer_mode_desc,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: PreferencesService.getTransferSequentialMode(),
                            activeColor: theme.colorScheme.primary,
                            onChanged: (val) {
                              PreferencesService.saveTransferSequentialMode(val);
                              setState(() {});
                            },
                          ),
                        ),
                        trailingInteractive: true,
                        onTap: () {
                          PreferencesService.saveTransferSequentialMode(
                            !PreferencesService.getTransferSequentialMode(),
                          );
                          setState(() {});
                        },
                      ),
                  ],
                  // ===== Search status grouping 2: Category page settings =====
                  if (_shouldShowHeader(categoryGroupList)) ...[
                    _buildSectionHeader(theme, L10n.of(context).ui_settings_category_page),
                    if (customizeShortcutsVis)
                      SettingsTile(
                        icon: Broken.setting_2,
                        title: L10n.of(context).msge7d18d73,
                        subtitle: L10n.of(context).msg036fe6a4,
                        onTap: () => QuickCategoriesGrid.showCustomizeDialog(context),
                      ),
                  ],
                  // (The original "Appearance and Theme" independent group has been merged into the "General Settings" group above)
                  // ===== Search status group three: Browse page settings (file browser and navigation) =====
                  if (_shouldShowHeader(browseGroupList)) ...[
                    const SizedBox(height: 24),
                    _buildSectionHeader(theme, L10n.of(context).msg1cfeaace),
                    if (showAddressBarVis)
                      SettingsTile(
                        icon: Broken.edit,
                        title: L10n.of(context).msg26e4c5d6,
                        subtitle: L10n.of(context).windows1,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.showAddressBar,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleShowAddressBar(),
                          ),
                        ),
                        onTap: () => fileManager.toggleShowAddressBar(),
                      ),
                    if (showFloatingVis)
                      SettingsTile(
                        icon: Broken.add_square,
                        title: L10n.of(context).ui_show_action_bar,
                        subtitle: L10n.of(context).msg11b1ec65,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.showFloatingAddButton,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleFloatingAddButton(),
                          ),
                        ),
                        onTap: () => fileManager.toggleFloatingAddButton(),
                      ),
                    if (showHiddenVis)
                      SettingsTile(
                        icon: Broken.folder_open,
                        title: L10n.of(context).msg124d9054,
                        subtitle: L10n.of(context).msg7e7765b6,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.showHiddenFiles,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleHiddenFiles(),
                          ),
                        ),
                        onTap: () => fileManager.toggleHiddenFiles(),
                      ),
                    if (autoOpenCreatedVis)
                      SettingsTile(
                        icon: Broken.folder_add,
                        title: L10n.of(context).auto_open_created_folder,
                        subtitle: L10n.of(context).auto_open_created_folder_desc,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.autoOpenCreatedFolder,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleAutoOpenCreatedFolder(),
                          ),
                        ),
                        onTap: () => fileManager.toggleAutoOpenCreatedFolder(),
                      ),
                    if (highlightFolderVis)
                      SettingsTile(
                        icon: Broken.colorfilter,
                        title: L10n.of(context).msgd33e3082,
                        subtitle: L10n.of(context).msgdd69671b,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.enableFolderHighlight,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleEnableFolderHighlight(),
                          ),
                        ),
                        onTap: () => fileManager.toggleEnableFolderHighlight(),
                      ),
                    if (multipleTabsVis)
                      SettingsTile(
                        icon: Broken.category,
                        title: L10n.of(context).ui_enable_multi_tabs,
                        subtitle: L10n.of(context).msg4b0a7063,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.enableMultipleTabs,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => toggleMultiTabsWithScope(context, fileManager, theme),
                          ),
                        ),
                        onTap: () => toggleMultiTabsWithScope(context, fileManager, theme),
                      ),
                    if (splitScreenVis)
                      SettingsTile(
                        icon: Icons.splitscreen,
                        title: L10n.of(context).ui_enable_split_screen,
                        subtitle: L10n.of(context).msgf04ac00d,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.enableSplitScreen,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleSplitScreen(),
                          ),
                        ),
                        onTap: () => fileManager.toggleSplitScreen(),
                      ),
                    if (dragDropVis)
                      SettingsTile(
                        icon: Broken.folder_connection,
                        title: L10n.of(context).ui_enable_drag_drop,
                        subtitle: L10n.of(context).msgad54815d,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.enableDragDrop,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleEnableDragDrop(),
                          ),
                        ),
                        onTap: () => fileManager.toggleEnableDragDrop(),
                      ),
                    if (confirmDragVis)
                      Padding(
                        padding: const EdgeInsets.only(left: 16.0),
                        child: SettingsTile(
                          icon: Broken.task_square,
                          title: L10n.of(context).ui_confirm_drag_drop,
                          subtitle: L10n.of(context).msg5dff8f2d,
                          trailing: Transform.scale(
                            scale: 0.85,
                            child: Switch(
                              value: fileManager.showDragDropDialog,
                              activeColor: theme.colorScheme.primary,
                              onChanged: (_) => fileManager.toggleShowDragDropDialog(),
                            ),
                          ),
                          onTap: () => fileManager.toggleShowDragDropDialog(),
                        ),
                      ),
                  ],
                  // ===== Search status group three (continued): Browse page settings (list and layout style) =====
                  if (_shouldShowHeader(browseGroupList)) ...[
                    const SizedBox(height: 24),
                    _buildSectionHeader(theme, L10n.of(context).ui_list_layout_style),
                    if (folderFileCountVis)
                      SettingsTile(
                        icon: Broken.document_text_1,
                        title: L10n.of(context).msg86f3d70f,
                        subtitle: L10n.of(context).msg40e9c325,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.showFolderFileCount,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleFolderFileCount(),
                          ),
                        ),
                        onTap: () => fileManager.toggleFolderFileCount(),
                      ),
                    if (folderContentsVis)
                      SettingsTile(
                        icon: Broken.folder_open,
                        title: L10n.of(context).ui_show_folder_contents_count,
                        subtitle: L10n.of(context).msga517863e,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.showFolderContentsCount,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleFolderContentsCount(),
                          ),
                        ),
                        onTap: () => fileManager.toggleFolderContentsCount(),
                      ),
                    if (folderSizesVis)
                      SettingsTile(
                        icon: Broken.document_text_1,
                        title: L10n.of(context).ui_show_folder_size,
                        subtitle: L10n.of(context).msg59a24fcb,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.showFolderSizes,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleShowFolderSizes(),
                          ),
                        ),
                        onTap: () => fileManager.toggleShowFolderSizes(),
                      ),
                    // "Time and Date Display" has been moved to the "General Settings" group (see above) and will not be repeated here.
                    if (adaptiveNamesVis)
                      SettingsTile(
                        icon: Broken.text,
                        title: L10n.of(context).ui_adaptive_multiline_names,
                        subtitle: L10n.of(context).msg1eda8a50,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.adaptiveMultiLineNames,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleAdaptiveMultiLineNames(),
                          ),
                        ),
                        onTap: () => fileManager.toggleAdaptiveMultiLineNames(),
                      ),
                    if (hideActionButtonsVis) ...[
                      SettingsTile(
                        icon: Icons.more_vert_rounded,
                        title: L10n.of(context).ui_show_action_menu_buttons,
                        subtitle: fileManager.showActionMenuButtons
                            ? getActionMenuModeLabel(
                                context,
                                fileManager.actionMenuDisplayMode,
                              )
                            : L10n.of(context).ui_action_menu_subtitle,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.showActionMenuButtons,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (val) {
                              fileManager.setShowActionMenuButtons(val);
                              // Display mode selection pops up when turned on; does not pop up when turned off
                              if (val) {
                                showActionMenuModePicker(
                                  context,
                                  fileManager,
                                  theme,
                                );
                              }
                            },
                          ),
                        ),
                        trailingInteractive: true,
                        onTap: () {
                          fileManager.setShowActionMenuButtons(true);
                          showActionMenuModePicker(
                            context,
                            fileManager,
                            theme,
                          );
                        },
                      ),
                    ],
                    SettingsTile(
                      icon: Icons.info_outline_rounded,
                      title: L10n.of(context).ui_trailing_info_when_hidden,
                      subtitle: getTrailingInfoTypeLabel(context, fileManager.trailingInfoType),
                      onTap: () => showTrailingInfoTypePickerDialog(context, fileManager, theme),
                    ),
                  ],
                  // ===== Search status group 4: Navigation bar and bottom bar =====
                  // (The original "Media and Default Actions" group has been merged into the "General Settings" group above;
                  // The panel entrance and three switches are diverted from "General and Behavior" here.)
                  if (_shouldShowHeader(navGroupList)) ...[
                    const SizedBox(height: 24),
                    _buildSectionHeader(theme, L10n.of(context).ui_settings_nav_and_bar),
                    if (navBarVis)
                      SettingsTile(
                        icon: Broken.menu,
                        // Issue #42: The entry title is changed from "Navigation Bar" to "Navigation Bar Settings".
                        // The subtitle still expresses "on/off" and "position" at the same time.
                        title: L10n.of(context).ui_nav_bar_settings,
                        // The subtitle expresses "on/off" and "position" at the same time: when closing, the common "off/off" is reused.
                        // Copy(crypt_filename_enc_off, unrelated to its crypt purpose) to avoid adding new keys for 10 languages.
                        subtitle: !fileManager.bottomNavBarEnabled
                            ? L10n.of(context).crypt_filename_enc_off
                            : (fileManager.showBottomActionBar
                                ? L10n.of(context).msg8c414b06
                                : L10n.of(context).msge34c23ff),
                        trailing: Icon(Broken.arrow_right_3, size: 18, color: theme.colorScheme.onSurface.withValues(alpha: 0.3)),
                        onTap: () => NavBarSettingsSheet.show(context),
                      ),
                    // The following three switches are the same provider in the NavBarSettingsSheet panel
                    // State (Pure UI dual entry), search state retains inline entries for easy retrieval.
                    SettingsTile(
                      icon: Broken.menu_1,
                      title: L10n.of(context).ui_hide_nav_labels,
                      subtitle: L10n.of(context).msgce732d8a,
                      trailing: Transform.scale(
                        scale: 0.85,
                        child: Switch(
                          value: fileManager.hideNavLabels,
                          activeColor: theme.colorScheme.primary,
                          onChanged: (_) => fileManager.toggleHideNavLabels(),
                        ),
                      ),
                      onTap: () => fileManager.toggleHideNavLabels(),
                    ),
                    if (hideNavBarVis)
                      SettingsTile(
                        icon: Icons.android,
                        title: L10n.of(context).msga1fbf3c6,
                        subtitle: L10n.of(context).msg02dddc02,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.hideNavigationBar,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleHideNavigationBar(),
                          ),
                        ),
                        onTap: () => fileManager.toggleHideNavigationBar(),
                      ),
                    if (hideActionTextVis)
                      SettingsTile(
                        icon: Icons.label_off_rounded,
                        title: L10n.of(context).ui_hide_action_text,
                        subtitle: L10n.of(context).msg9b7639ac,
                        trailing: Transform.scale(
                          scale: 0.85,
                          child: Switch(
                            value: fileManager.hideActionText,
                            activeColor: theme.colorScheme.primary,
                            onChanged: (_) => fileManager.toggleHideActionText(),
                          ),
                        ),
                        onTap: () => fileManager.toggleHideActionText(),
                      ),
                  ],
                ],
              ],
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

/// Group subtitle (originally the State method, after reorganization, it is used in both the
/// "General Settings" subpage and the search state, and is promoted to a top-level private function
/// for reuse in multiple places in this document).
Widget _buildSectionHeader(ThemeData theme, String title) {
  return Padding(
    padding: const EdgeInsets.only(left: 8, bottom: 8, top: 8),
    child: Text(
      title.toUpperCase(),
      style: TextStyle(
        color: theme.colorScheme.primary.withValues(alpha: 0.8),
        fontSize: 12,
        fontWeight: FontWeight.bold,
        letterSpacing: 1.2,
      ),
    ),
  );
}

/// Open the VirusTotal configuration page, return and click "Whether API Key has been configured"
/// to synchronize the setting value of the scan switch (the original APK installation subpage
/// "Security Scan" logic will be migrated with it, and the search state is shared with the "General
/// Settings" subpage). Returns the enabled status after synchronization for the caller to refresh
/// their respective interface status.
Future<bool> _openVirusTotalConfigAndSync(BuildContext context) async {
  await Navigator.push(
    context,
    MaterialPageRoute(builder: (_) => const VirusTotalSettingsScreen()),
  );
  final key = VirusTotalService.getApiKey();
  final enabled = key != null && key.isNotEmpty;
  await PreferencesService.saveVirusTotalScanEnabled(enabled);
  return enabled;
}

// ----------------------------------------------------
// Three-dot operation button display mode: dialog radio selection (moved to browse_settings_screen.dart,
// Top-level tools that are still used in "General Settings" such as time and date subtitles are kept here)
// ----------------------------------------------------

/// Subtitle for time and date format settings: Current date format + 12/24 hour format.
String _getTimeDateSubtitle(
  BuildContext context,
  FileManagerProvider fileManager,
) {
  final l10n = L10n.of(context);
  final time = fileManager.use24HourFormat
      ? l10n.ui_time_fmt_24h
      : l10n.ui_time_fmt_12h;
  return '${fileManager.dateFormat} · $time';
}

// (The "Show three-dot action button" mode selection dialog and its option controls have been moved to "Browse Page Settings"
// showActionMenuModePicker/_buildActionMenuModeOption for browse_settings_screen.dart.)

// ----------------------------------------------------
// Time and date format selection dialog (top-level function, reused by multiple settings pages)
// ----------------------------------------------------

/// "Time and date format" selection dialog: 3 selections for date format + 2 selections for time
/// format. Click to take effect immediately.
Future<void> _showTimeDateFormatPicker(
  BuildContext context,
  FileManagerProvider fileManager,
  ThemeData theme,
) async {
  final l10n = L10n.of(context);
  await showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    // The panel content is higher (3 choices for date + 2 choices for time + hide switch): By default, the bottom dialog is limited to
    // 9/16 Screen height, "OK" at the bottom will be cropped and cannot be clicked ⇒ The selection cannot be applied. Release the height here
    // upper limit and allow internal scrolling; at the same time, "click to take effect immediately" as a guarantee.
    isScrollControlled: true,
    constraints: BoxConstraints(
      maxHeight: MediaQuery.of(context).size.height * 0.85,
    ),
    builder: (sheetContext) => StatefulBuilder(
      builder: (_, setSheetState) {
        return SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                  child: Text(
                    l10n.ui_select_time_date_format,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                _buildPickerSectionLabel(theme, l10n.ui_date_format),
                _buildDateFormatOption(
                  sheetContext,
                  setSheetState,
                  theme,
                  fmt: 'dd/MM/yyyy',
                  label: l10n.ui_date_fmt_dmy,
                  sample: '30/09/2026',
                  selected: fileManager.dateFormat,
                  onSelect: (v) {
                    fileManager.setDateFormat(v);
                    setSheetState(() {});
                  },
                ),
                _buildDateFormatOption(
                  sheetContext,
                  setSheetState,
                  theme,
                  fmt: 'MM/dd/yyyy',
                  label: l10n.ui_date_fmt_mdy,
                  sample: '09/30/2026',
                  selected: fileManager.dateFormat,
                  onSelect: (v) {
                    fileManager.setDateFormat(v);
                    setSheetState(() {});
                  },
                ),
                _buildDateFormatOption(
                  sheetContext,
                  setSheetState,
                  theme,
                  fmt: 'yyyy-MM-dd',
                  label: l10n.ui_date_fmt_ymd,
                  sample: '2026-09-30',
                  selected: fileManager.dateFormat,
                  onSelect: (v) {
                    fileManager.setDateFormat(v);
                    setSheetState(() {});
                  },
                ),
                _buildPickerSectionLabel(theme, l10n.ui_time_format),
                _buildTimeFormatOption(
                  sheetContext,
                  setSheetState,
                  theme,
                  use24: true,
                  label: l10n.ui_time_fmt_24h,
                  sample: '21:30',
                  selectedUse24: fileManager.use24HourFormat,
                  onSelect: (v) {
                    fileManager.setUse24HourFormat(v);
                    setSheetState(() {});
                  },
                ),
                _buildTimeFormatOption(
                  sheetContext,
                  setSheetState,
                  theme,
                  use24: false,
                  label: l10n.ui_time_fmt_12h,
                  sample: '09:30 PM',
                  selectedUse24: fileManager.use24HourFormat,
                  onSelect: (v) {
                    fileManager.setUse24HourFormat(v);
                    setSheetState(() {});
                  },
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      // The selection takes effect immediately, just close the panel here.
                      onPressed: () => Navigator.pop(sheetContext),
                      child: Text(l10n.ui_confirm),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

/// Group title in the dialog (date format/time format).
Widget _buildPickerSectionLabel(ThemeData theme, String text) {
  return Padding(
    padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
    child: Align(
      alignment: Alignment.centerLeft,
      child: Text(
        text,
        style: theme.textTheme.labelMedium?.copyWith(
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.bold,
        ),
      ),
    ),
  );
}

/// Date format radio option (with sample preview).
Widget _buildDateFormatOption(
  BuildContext sheetContext,
  StateSetter setSheetState,
  ThemeData theme, {
  required String fmt,
  required String label,
  required String sample,
  required String selected,
  required ValueChanged<String> onSelect,
}) {
  final isSelected = selected == fmt;
  return ListTile(
    leading: Icon(
      Icons.calendar_today_outlined,
      color: isSelected
          ? theme.colorScheme.primary
          : theme.colorScheme.onSurface.withValues(alpha: 0.5),
    ),
    title: Text(label),
    subtitle: Text(
      sample,
      style: theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
      ),
    ),
    trailing: Icon(
      isSelected
          ? Icons.radio_button_checked_rounded
          : Icons.radio_button_off_rounded,
      color: isSelected
          ? theme.colorScheme.primary
          : theme.colorScheme.onSurface.withValues(alpha: 0.3),
      size: 22,
    ),
    onTap: () => onSelect(fmt),
  );
}

/// Time format radio option (12 hour / 24 hour, with sample preview).
Widget _buildTimeFormatOption(
  BuildContext sheetContext,
  StateSetter setSheetState,
  ThemeData theme, {
  required bool use24,
  required String label,
  required String sample,
  required bool selectedUse24,
  required ValueChanged<bool> onSelect,
}) {
  final isSelected = use24 == selectedUse24;
  return ListTile(
    leading: Icon(
      Icons.schedule_rounded,
      color: isSelected
          ? theme.colorScheme.primary
          : theme.colorScheme.onSurface.withValues(alpha: 0.5),
    ),
    title: Text(label),
    subtitle: Text(
      sample,
      style: theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
      ),
    ),
    trailing: Icon(
      isSelected
          ? Icons.radio_button_checked_rounded
          : Icons.radio_button_off_rounded,
      color: isSelected
          ? theme.colorScheme.primary
          : theme.colorScheme.onSurface.withValues(alpha: 0.3),
      size: 22,
    ),
    onTap: () => onSelect(use24),
  );
}

// ----------------------------------------------------
// Reusable Settings Tile
// ----------------------------------------------------
class SettingsTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;
  final Widget? trailing;

  /// Whether to allow trailing (like Switch) to receive clicks themselves. When the default is
  /// false, trailing is wrapped by IgnorePointer, and clicking on the entire row only triggers
  /// [onTap]; after setting it to true, the switch can be clicked separately, which is used for the
  /// setting item of "click the switch to switch and pop up the window".
  final bool trailingInteractive;

  const SettingsTile({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.onTap,
    this.trailing,
    this.trailingInteractive = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      elevation: 0,
      margin: const EdgeInsets.symmetric(vertical: 4),
      color: theme.colorScheme.surface.withValues(alpha: 0.5),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: theme.colorScheme.outline.withValues(alpha: 0.1)),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        leading: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(icon, color: theme.colorScheme.primary, size: 22),
        ),
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
        subtitle: Text(subtitle, style: TextStyle(fontSize: 13, color: theme.colorScheme.onSurface.withValues(alpha: 0.6))),
        trailing: trailing != null
            ? (trailingInteractive
                ? trailing
                : IgnorePointer(child: trailing))
            : null,
        onTap: onTap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
    );
  }
}

/// Settings page "Group Entry" card (v2.3): replaces the original accordion folding header - click
/// to enter the corresponding full-screen subpage via MaterialPageRoute, no longer a drop-down
/// expansion.
///
/// Visually, the original CollapsibleSection card header is used: rounded corner 16 stroke card +
/// primary 10% icon box + w600 16 title; the end of the line arrow is Icons.chevron_right,
/// highlighted with the primary color (distinguished from the 40% transparency arrow of the
/// ordinary line, to clarify "can enter"). For the two sets of entry lists "General Settings" and
/// "Browse Page Settings" to be reused across files (browse_settings_screen.dart is also used by
/// importing this file).
class SettingsGroupEntryCard extends StatelessWidget {
  const SettingsGroupEntryCard({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    required this.onTap,
  });

  /// Grouped modeling icon (primary 10% bottom rounded corner 12 squares displayed in primary
  /// color).
  final IconData icon;

  /// Group title.
  final String title;

  /// Optional subtitle: A one-sentence summary of the settings contained in this group. When null,
  /// the subtitle is not rendered (ListTile maintains a single row height); when the value is
  /// present, the row height naturally increases with the copy - the style is exactly the same as
  /// [SettingsTile]'s subtitle (13px, onSurface 60%), ensuring a unified look and feel for rows on
  /// the same page.
  final String? subtitle;

  /// Click to enter the corresponding full-screen subpage.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      elevation: 0,
      margin: const EdgeInsets.symmetric(vertical: 4),
      color: theme.colorScheme.surface.withValues(alpha: 0.5),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: theme.colorScheme.outline.withValues(alpha: 0.1)),
      ),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        onTap: onTap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        leading: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(icon, color: theme.colorScheme.primary, size: 22),
        ),
        title: Text(
          title,
          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
        ),
        // When subtitle is null, the ListTile remains a single row; when it has a value, the row height naturally becomes higher.
        // The text style is consistent with the SettingsTile's subtitle (13px, 60% transparency).
        subtitle: subtitle == null
            ? null
            : Text(
                subtitle!,
                style: TextStyle(
                  fontSize: 13,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                ),
              ),
        trailing: Icon(
          Icons.chevron_right,
          size: 22,
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}

// ----------------------------------------------------
// Sub-Category Settings Screens
// ----------------------------------------------------

/// "General Settings" subpage (v2.3 reorganization): Changed to "Entry List" - language row + four
/// grouped entry cards, click through MaterialPageRoute to enter the corresponding full-screen
/// subpage (accordion folding is no longer used).
///
/// Group content is split into four subpages: Appearance & Themes / General & Behavior / Media &
/// Default Actions / APK Installation (see _AppearanceGroupScreen, etc. below). The prefs key and
/// provider read and write semantics of each switch remain unchanged, and are only moved from the
/// accordion group to the subpage; the fields and methods such as cache cleaning/Shizuku status in
/// the original State are also moved to the corresponding subpage State.
class GeneralSettingsScreen extends StatelessWidget {
  const GeneralSettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final fileManager = context.watch<FileManagerProvider>();
    // "Navigation bar is permanent in other pages": When turned on, this page (full-screen routing) also displays the same bottom as the homepage.
    // 4-tab - Click HomeScreen.pendingTabSwitch to return to the homepage and switch to the corresponding tab;
    // When the switch is turned off, you will return to this page as is, and the behavior will be the same as before accessing.
    return PersistentNavBarScope(
      child: Scaffold(
      appBar: AppBar(
        title: Text(L10n.of(context).ui_settings_general),
        leading: const CircledBackButton(),
      ),
      body: SafeArea(
        child: ListView(
          physics: const BouncingScrollPhysics(),
          padding: EdgeInsets.only(top: 16, left: 16, right: 16, bottom: MediaQuery.paddingOf(context).bottom + 16),
          children: [
            // —— Language: Restore to "with subtitle" form —— The subtitle displays the currently selected one in real time
            // Language name (reuse the same value logic of the language selection dialog _getCurrentLocaleName;
            // This line is automatically refreshed after the appStateKey is globally rebuilt after switching languages). There is also an entrance card
            // subtitle, the line height remains consistent throughout the page.
            SettingsGroupEntryCard(
              icon: Broken.language_circle,
              title: L10n.of(context).ui_language,
              subtitle: _getCurrentLocaleName(context, PreferencesService.getAppLocale()),
              onTap: () => _showLanguagePickerDialog(context),
            ),
            // ===== Appearance and Theme: Entrance Card → Full Screen Subpage =====
            SettingsGroupEntryCard(
              icon: Broken.color_swatch,
              title: L10n.of(context).ui_appearance_theme,
              subtitle: L10n.of(context).ui_settings_appearance_desc,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const _AppearanceGroupScreen()),
              ),
            ),
            // ===== General and Behavior: Entry Card → Full Screen Subpage =====
            SettingsGroupEntryCard(
              icon: Broken.setting,
              title: L10n.of(context).msgfdae44c3,
              subtitle: L10n.of(context).ui_settings_behavior_desc,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const _BehaviorGroupScreen()),
              ),
            ),
            // ===== Media and Default Actions: Entry Card → Full Screen Subpage =====
            SettingsGroupEntryCard(
              icon: Broken.play_circle,
              title: L10n.of(context).msga4333788,
              subtitle: L10n.of(context).ui_settings_media_ops_desc,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const _MediaDefaultOpsGroupScreen()),
              ),
            ),
            // ===== APK Installation: Entry Card → Full Screen Subpage =====
            SettingsGroupEntryCard(
              icon: Broken.mobile,
              title: L10n.of(context).vt_install_settings_title,
              subtitle: L10n.of(context).ui_settings_apk_install_desc,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const _ApkInstallGroupScreen()),
              ),
            ),
            const SizedBox(height: 12),
            _buildSectionHeader(theme, L10n.of(context).ui_settings_diagnostics),
            SettingsTile(
              icon: Broken.code,
              title: L10n.of(context).ui_debug_logging,
              subtitle: L10n.of(context).ui_debug_logging_desc,
              trailing: Transform.scale(
                scale: 0.85,
                child: Switch(
                  value: fileManager.debugLoggingEnabled,
                  activeColor: theme.colorScheme.primary,
                  onChanged: fileManager.setDebugLoggingEnabled,
                ),
              ),
              trailingInteractive: true,
              onTap: () => fileManager.setDebugLoggingEnabled(
                !fileManager.debugLoggingEnabled,
              ),
            ),
            SettingsGroupEntryCard(
              icon: Broken.document_text,
              title: L10n.of(context).ui_debug_logs,
              subtitle: L10n.of(context).ui_debug_logs_desc,
              onTap: () => DebugLogScreen.show(context),
            ),
          ],
        ),
      ),
      ),
    );
  }
}

/// "Appearance and Theme" full-screen subpage (original accordion group 0 content is imported as
/// is, 6 items in total).
///
/// Pure UI migration: still read and write the same field in [FileManagerProvider] and move it to
/// [PreferencesService], the visual and semantics remain unchanged.
class _AppearanceGroupScreen extends StatelessWidget {
  const _AppearanceGroupScreen();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fileManager = context.watch<FileManagerProvider>();

    // "Navigation bar permanent on other pages" access (see the same package of GeneralSettingsScreen for details).
    return PersistentNavBarScope(
      child: Scaffold(
      appBar: AppBar(
        title: Text(L10n.of(context).ui_appearance_theme),
        leading: const CircledBackButton(),
      ),
      body: SafeArea(
        child: ListView(
          physics: const BouncingScrollPhysics(),
          padding: EdgeInsets.only(top: 16, left: 16, right: 16, bottom: MediaQuery.paddingOf(context).bottom + 16),
          children: [
            SettingsTile(
              icon: Broken.colorfilter,
              title: L10n.of(context).msg1b9633fe,
              subtitle: _getAccentColorLabel(context, fileManager.accentColorOption),
              onTap: () => _showThemePickerDialog(context, fileManager, theme),
            ),
            SettingsTile(
              icon: FileUtils.getFolderIcon(fileManager.folderIconOption),
              title: L10n.of(context).msg64db4c2d,
              subtitle: _getFolderIconLabel(context, fileManager.folderIconOption),
              onTap: () => _showFolderIconPickerDialog(context, fileManager, theme),
            ),
            SettingsTile(
              icon: Broken.moon,
              title: L10n.of(context).amoled1,
              subtitle: L10n.of(context).amoled2,
              trailing: Transform.scale(
                scale: 0.85,
                child: Switch(
                  value: fileManager.amoledMode,
                  activeColor: theme.colorScheme.primary,
                  onChanged: (_) => fileManager.toggleAmoledMode(),
                ),
              ),
              onTap: () => fileManager.toggleAmoledMode(),
            ),
            SettingsTile(
              icon: Broken.category,
              title: L10n.of(context).ui_app_icon,
              subtitle: _getAppIconLabel(context, fileManager.activeAppIcon),
              onTap: () => _showAppIconPickerDialog(context, fileManager, theme),
            ),
            SettingsTile(
              icon: Broken.text,
              title: L10n.of(context).msg5228b59f,
              subtitle: _getFontFamilyLabel(context, fileManager.fontFamilyOption),
              onTap: () => _showFontFamilyPickerDialog(context, fileManager, theme),
            ),
            SettingsTile(
              icon: Broken.shapes,
              title: L10n.of(context).msg2c3c5a35,
              subtitle: fileManager.categoryIconShape == 'square' ? L10n.of(context).ui_square : L10n.of(context).ui_circle,
              onTap: () => _showCategoryIconShapePickerDialog(context, fileManager, theme),
            ),
          ],
        ),
      ),
      ),
    );
  }
}

/// "General and Behavior" full-screen subpage (original accordion group 1 content is imported as
/// is, 4 items in total).
///
/// Pure UI migration: default homepage/sliding mode/remember last folder/time and date format,
/// reading and writing semantics remain unchanged.
class _BehaviorGroupScreen extends StatelessWidget {
  const _BehaviorGroupScreen();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fileManager = context.watch<FileManagerProvider>();

    // "Navigation bar permanent on other pages" access (see the same package of GeneralSettingsScreen for details).
    return PersistentNavBarScope(
      child: Scaffold(
      appBar: AppBar(
        title: Text(L10n.of(context).msgfdae44c3),
        leading: const CircledBackButton(),
      ),
      body: SafeArea(
        child: ListView(
          physics: const BouncingScrollPhysics(),
          padding: EdgeInsets.only(top: 16, left: 16, right: 16, bottom: MediaQuery.paddingOf(context).bottom + 16),
          children: [
            SettingsTile(
              icon: Broken.folder_favorite,
              title: L10n.of(context).msga432d127,
              subtitle: fileManager.defaultToBrowseScreen ? L10n.of(context).msg2c8a394a : L10n.of(context).msg226fc6ae,
              trailing: Icon(Broken.arrow_right_3, size: 18, color: theme.colorScheme.onSurface.withValues(alpha: 0.3)),
              onTap: () => _showDefaultHomeDialog(context, fileManager),
            ),
            SettingsTile(
              icon: Broken.arrow_swap,
              title: L10n.of(context).msgd48a082d,
              subtitle: fileManager.swipeMode == 'single' ? L10n.of(context).msgaac01f32 : L10n.of(context).msgbc9bf336,
              trailing: Icon(Broken.arrow_right_3, size: 18, color: theme.colorScheme.onSurface.withValues(alpha: 0.3)),
              onTap: () => _showSwipeModeDialog(context, fileManager),
            ),
            SettingsTile(
              icon: Broken.folder_open,
              title: L10n.of(context).msg59c7debc,
              subtitle: L10n.of(context).msgd1591ba4,
              trailing: Transform.scale(
                scale: 0.85,
                child: Switch(
                  value: fileManager.rememberLastFolder,
                  activeColor: theme.colorScheme.primary,
                  onChanged: (_) => fileManager.toggleRememberLastFolder(),
                ),
              ),
              onTap: () => fileManager.toggleRememberLastFolder(),
            ),
            // ——Time and date display (original "list and layout style" moved in)——
            SettingsTile(
              icon: Icons.access_time_rounded,
              title: L10n.of(context).ui_time_date_format,
              subtitle: _getTimeDateSubtitle(context, fileManager),
              trailing: Transform.scale(
                scale: 0.85,
                child: Switch(
                  // On = Show time/date, Off = Hide
                  value: !fileManager.hideTimeAndDate,
                  activeColor: theme.colorScheme.primary,
                  // The settings panel will only pop up when "On (Display)" is turned on; it will not pop up when turned off.
                  onChanged: (val) {
                    fileManager.setHideTimeAndDate(!val);
                    if (val) {
                      _showTimeDateFormatPicker(
                        context,
                        fileManager,
                        theme,
                      );
                    }
                  },
                ),
              ),
              trailingInteractive: true,
              onTap: () => _showTimeDateFormatPicker(
                context,
                fileManager,
                theme,
              ),
            ),
          ],
        ),
      ),
      ),
    );
  }
}

/// "Media and Default Operations" full-screen subpage (original accordion group 2 content is
/// imported as is, 7 items in total).
///
/// Pure UI migration: The remote cache cleaning status (_autoCleanMinutes /
/// _remoteThumbnailPreview) of the original "Media Preferences" subpage is moved to this State, and
/// the "Delete File Confirmation" (the only remaining item of the original "File Operation and
/// Viewer" subpage) is also on this page. The semantics of reading and writing remain unchanged.
class _MediaDefaultOpsGroupScreen extends StatefulWidget {
  const _MediaDefaultOpsGroupScreen();

  @override
  State<_MediaDefaultOpsGroupScreen> createState() => _MediaDefaultOpsGroupScreenState();
}

class _MediaDefaultOpsGroupScreenState extends State<_MediaDefaultOpsGroupScreen> {
  // —— The following fields and methods are migrated from the original _GeneralSettingsScreenState ("Media Preferences" section) ——
  int _autoCleanMinutes = 0;
  bool _remoteThumbnailPreview = false;

  @override
  void initState() {
    super.initState();
    _autoCleanMinutes = PreferencesService.getRemoteCacheAutoCleanMinutes();
    _remoteThumbnailPreview = PreferencesService.getRemoteMediaThumbnailPreview();
  }

  /// Split minutes into days, hours, minutes
  List<int> _splitDuration(int totalMinutes) {
    final days = totalMinutes ~/ (24 * 60);
    final hours = (totalMinutes % (24 * 60)) ~/ 60;
    final minutes = totalMinutes % 60;
    return [days, hours, minutes];
  }

  /// Combine days, hours, minutes into total minutes
  int _mergeDuration(int days, int hours, int minutes) {
    return days * 24 * 60 + hours * 60 + minutes;
  }

  String _getAutoCleanLabel(int totalMinutes) {
    if (totalMinutes <= 0) {
      return L10n.of(context).ui_no_auto_clean;
    }
    final parts = <String>[];
    final d = _splitDuration(totalMinutes);
    if (d[0] > 0) parts.add('${d[0]} ${L10n.of(context).msg_cache_clean_unit_day}');
    if (d[1] > 0) parts.add('${d[1]} ${L10n.of(context).msg_cache_clean_unit_hour}');
    if (d[2] > 0) parts.add('${d[2]} ${L10n.of(context).msg_cache_clean_unit_minute}');
    if (parts.isEmpty) {
      return L10n.of(context).ui_no_auto_clean;
    }
    return parts.join(' ');
  }

  Future<void> _clearRemoteCache() async {
    try {
      // Use the same implementation as "automatic cleaning" (CacheCleanService is the only entry): only clear the cache,
      // Diagnostic and user data are never touched (Backups / crash / Receive / webdav_debug.log).
      // Previously, this was a second copy that was repeated line by line. Once the two places were out of sync, the crash scene would be deleted.
      // (2026-09-25 The root cause of the accident, please see the class annotation of CacheCleanService for details).
      await CacheCleanService.wipe();

      // At the same time, clear the remaining cache locations of the old version.
      final oldCacheDirs = [
        '/storage/emulated/0/Android/data/com.n1g31.z3nf113/cache/remote_cache',
        '/storage/emulated/0/Android/data/com.n1g31.z3nf113/cache/remote_thumbnails',
      ];
      for (final dir in oldCacheDirs) {
        final d = Directory(dir);
        if (d.existsSync()) await d.delete(recursive: true);
      }
      await PreferencesService.saveRemoteCacheLastCleanTime(DateTime.now().millisecondsSinceEpoch);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).ui_clear_remote_cache_success),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).ui_clear_remote_cache_failed),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  void _showAutoCleanPicker() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      // Disable pull-down closing: otherwise when sliding down on the scroll wheel, the drag will penetrate the dialog and shrink it.
      // It can still be closed by clicking outside the dialog/back key.
      enableDrag: false,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) {
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(ctx).size.height * 0.8,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 40, height: 4,
                    decoration: BoxDecoration(color: Colors.grey.withValues(alpha: 0.3), borderRadius: BorderRadius.circular(2)),
                  ),
                  const SizedBox(height: 16),
                  Text(L10n.of(context).msgd9f142c4,
                      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 8),
                  ListTile(
                    leading: Icon(Broken.trash, color: Theme.of(ctx).colorScheme.error),
                    title: Text(L10n.of(context).ui_clear_remote_cache),
                    subtitle: Text(L10n.of(context).msg5472ef41, style: const TextStyle(fontSize: 12)),
                    onTap: () {
                      Navigator.pop(ctx);
                      _clearRemoteCache();
                    },
                  ),
                  const Divider(height: 1),
                  const SizedBox(height: 8),
                  // No automatic cleaning option
                  ListTile(
                    leading: Icon(
                      _autoCleanMinutes <= 0 ? Icons.check_circle_rounded : Icons.circle_outlined,
                      color: _autoCleanMinutes <= 0 ? Theme.of(ctx).colorScheme.primary : Colors.grey,
                    ),
                    title: Text(L10n.of(context).ui_no_auto_clean),
                    onTap: () {
                      setState(() => _autoCleanMinutes = 0);
                      PreferencesService.saveRemoteCacheAutoCleanMinutes(0);
                      // Cancel automatic cleanup timer
                      startAutoCleanTimer();
                      Navigator.pop(ctx);
                    },
                  ),
                  const Divider(height: 1),
                  // Auto Clean - Time Interval Selector
                  ListTile(
                    leading: Icon(
                      _autoCleanMinutes > 0 ? Icons.check_circle_rounded : Icons.circle_outlined,
                      color: _autoCleanMinutes > 0 ? Theme.of(ctx).colorScheme.primary : Colors.grey,
                    ),
                    title: Text(L10n.of(context).msg_auto_clean_cache),
                    subtitle: _autoCleanMinutes > 0
                        ? Text(_getAutoCleanLabel(_autoCleanMinutes), style: const TextStyle(fontSize: 12))
                        : Text(L10n.of(context).msg_auto_clean_cache_hint, style: const TextStyle(fontSize: 12)),
                    onTap: () {
                      Navigator.pop(ctx);
                      _showDurationPicker();
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// Show days/hours/minutes sliding selector
  void _showDurationPicker() {
    final current = _splitDuration(_autoCleanMinutes);
    int selectedDays = current[0];
    int selectedHours = current[1];
    int selectedMinutes = current[2];

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      // Disable pull-down closing: otherwise when sliding down on the scroll wheel, the drag will penetrate the dialog and shrink it.
      // It can still be closed by clicking outside the dialog/back key.
      enableDrag: false,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 40, height: 4,
                      decoration: BoxDecoration(
                          color: Colors.grey.withValues(alpha: 0.3),
                          borderRadius: BorderRadius.circular(2)),
                    ),
                    const SizedBox(height: 16),
                    Text(L10n.of(context).msg_auto_clean_cache,
                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 8),
                    Text(L10n.of(context).msg_auto_clean_cache_picker_hint,
                        style: TextStyle(fontSize: 12, color: Colors.grey[600])),
                    const SizedBox(height: 20),
                    SizedBox(
                      height: 200,
                      child: Row(
                        children: [
                          // Days selector 0-31
                          Expanded(
                            child: _buildDurationWheel(
                              context: ctx,
                              label: L10n.of(context).msg_cache_clean_unit_day,
                              itemCount: 32, // 0-31
                              initialItem: selectedDays,
                              onChanged: (index) {
                                setSheetState(() => selectedDays = index);
                              },
                            ),
                          ),
                          // Hour selector 0-24
                          Expanded(
                            child: _buildDurationWheel(
                              context: ctx,
                              label: L10n.of(context).msg_cache_clean_unit_hour,
                              itemCount: 25, // 0-24
                              initialItem: selectedHours,
                              onChanged: (index) {
                                setSheetState(() => selectedHours = index);
                              },
                            ),
                          ),
                          // Minute selector 0-60
                          Expanded(
                            child: _buildDurationWheel(
                              context: ctx,
                              label: L10n.of(context).msg_cache_clean_unit_minute,
                              itemCount: 61, // 0-60
                              initialItem: selectedMinutes,
                              onChanged: (index) {
                                setSheetState(() => selectedMinutes = index);
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Row(
                        children: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: Text(L10n.of(context).ui_cancel),
                          ),
                          const Spacer(),
                          FilledButton(
                            onPressed: () {
                              final total = _mergeDuration(selectedDays, selectedHours, selectedMinutes);
                              setState(() => _autoCleanMinutes = total);
                              PreferencesService.saveRemoteCacheAutoCleanMinutes(total);
                              // Restart the autoclean timer to apply the new interval
                              startAutoCleanTimer();
                              Navigator.pop(ctx);
                            },
                            style: FilledButton.styleFrom(
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12)),
                            ),
                            child: Text(L10n.of(context).msg_cache_clean_confirm),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// Construct a scrolling selection wheel for a single unit of time
  Widget _buildDurationWheel({
    required BuildContext context,
    required String label,
    required int itemCount,
    required int initialItem,
    required ValueChanged<int> onChanged,
  }) {
    final theme = Theme.of(context);
    final controller = FixedExtentScrollController(initialItem: initialItem);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(label, style: TextStyle(fontSize: 13, color: theme.colorScheme.primary, fontWeight: FontWeight.w600)),
        ),
        Expanded(
          child: Stack(
            alignment: Alignment.center,
            children: [
              // Center selection highlight bar
              Container(
                height: 36,
                margin: const EdgeInsets.symmetric(horizontal: 4),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primaryContainer.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              NotificationListener<ScrollNotification>(
                onNotification: (notification) {
                  if (notification is ScrollEndNotification) {
                    final selectedIndex = (controller.selectedItem).round() % itemCount;
                    if (selectedIndex < 0) {
                      onChanged(0);
                    } else {
                      onChanged(selectedIndex);
                    }
                  }
                  return false;
                },
                child: ListWheelScrollView.useDelegate(
                  controller: controller,
                  itemExtent: 36,
                  perspective: 0.003,
                  diameterRatio: 1.2,
                  physics: const FixedExtentScrollPhysics(),
                  childDelegate: ListWheelChildBuilderDelegate(
                    builder: (ctx, index) {
                      if (index < 0 || index >= itemCount) return null;
                      return Center(
                        child: Text(
                          '$index',
                          style: TextStyle(
                            fontSize: 18,
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                      );
                    },
                    childCount: itemCount,
                  ),
                  onSelectedItemChanged: (index) {
                    onChanged(index);
                  },
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fileManager = context.watch<FileManagerProvider>();

    // "Navigation bar permanent on other pages" access (see the same package of GeneralSettingsScreen for details).
    return PersistentNavBarScope(
      child: Scaffold(
      appBar: AppBar(
        title: Text(L10n.of(context).msga4333788),
        leading: const CircledBackButton(),
      ),
      body: SafeArea(
        child: ListView(
          physics: const BouncingScrollPhysics(),
          padding: EdgeInsets.only(top: 16, left: 16, right: 16, bottom: MediaQuery.paddingOf(context).bottom + 16),
          children: [
            SettingsTile(
              icon: Broken.image,
              title: L10n.of(context).ui_show_media_previews,
              subtitle: L10n.of(context).msg57736228,
              trailing: Transform.scale(
                scale: 0.85,
                child: Switch(
                  value: fileManager.showMediaPreviews,
                  activeColor: theme.colorScheme.primary,
                  onChanged: (_) => fileManager.toggleMediaPreviews(),
                ),
              ),
              onTap: () => fileManager.toggleMediaPreviews(),
            ),
            SettingsTile(
              icon: Broken.setting_3,
              title: L10n.of(context).msg6fdc09ac,
              subtitle: L10n.of(context).msg0a4b0442,
              trailing: Transform.scale(
                scale: 0.85,
                child: Switch(
                  value: fileManager.skipOpenWithDialog,
                  activeColor: theme.colorScheme.primary,
                  onChanged: (_) => fileManager.toggleSkipOpenWithDialog(),
                ),
              ),
              onTap: () => fileManager.toggleSkipOpenWithDialog(),
            ),
            // "Delete File Confirmation" (the removed "File Operation and Viewer" sub-page is imported):
            // Deleting files after closing will no longer prompt a secondary confirmation dialog.
            SettingsTile(
              icon: Broken.trash,
              title: L10n.of(context).ui_delete_confirm_enabled,
              subtitle: L10n.of(context).ui_delete_confirm_subtitle,
              trailing: Transform.scale(
                scale: 0.85,
                child: Switch(
                  value: fileManager.deleteConfirmEnabled,
                  activeColor: theme.colorScheme.primary,
                  onChanged: (_) => fileManager.toggleDeleteConfirmEnabled(),
                ),
              ),
              onTap: () => fileManager.toggleDeleteConfirmEnabled(),
            ),
            SettingsTile(
              icon: Broken.refresh_2,
              title: L10n.of(context).ui_reset_default_viewers,
              subtitle: L10n.of(context).msg50923c95,
              onTap: () async {
                await PreferencesService.clearAllDefaultOpenActions();
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(L10n.of(context).msg72b1f919),
                      behavior: SnackBarBehavior.floating,
                    ),
                  );
                }
              },
            ),
            const SizedBox(height: 8),
            SettingsTile(
              icon: Broken.image,
              title: L10n.of(context).ui_remote_media_thumbnail,
              subtitle: L10n.of(context).msg225f6249,
              trailing: Transform.scale(
                scale: 0.85,
                child: Switch(
                  value: _remoteThumbnailPreview,
                  activeColor: theme.colorScheme.primary,
                  onChanged: (val) {
                    setState(() => _remoteThumbnailPreview = val);
                    PreferencesService.saveRemoteMediaThumbnailPreview(val);
                  },
                ),
              ),
              onTap: () {
                final val = !_remoteThumbnailPreview;
                setState(() => _remoteThumbnailPreview = val);
                PreferencesService.saveRemoteMediaThumbnailPreview(val);
              },
            ),
            SettingsTile(
              icon: Broken.folder_open,
              title: L10n.of(context).ui_view_cache_dir,
              subtitle: L10n.of(context).msgac7687d9,
              trailing: Icon(Icons.chevron_right_rounded, color: theme.colorScheme.onSurface.withValues(alpha: 0.4)),
              onTap: () {
                final provider = context.read<FileManagerProvider>();
                // Set the path to be navigated and let HomeScreen load the directory after switching pages.
                provider.setPendingBrowseNavigation('/storage/emulated/0/Z3nF113', []);
                provider.setNavigateToBrowseTab(true);
                // Close all setting pages and return to the homepage
                Navigator.of(context).popUntil((route) => route.isFirst);
              },
            ),
            SettingsTile(
              icon: Broken.clock,
              title: L10n.of(context).msgd9f142c4,
              subtitle: _getAutoCleanLabel(_autoCleanMinutes),
              trailing: Icon(Icons.chevron_right_rounded, color: theme.colorScheme.onSurface.withValues(alpha: 0.4)),
              onTap: _showAutoCleanPicker,
            ),
          ],
        ),
      ),
      ),
    );
  }
}

/// "APK Installation" full-screen subpage (original accordion group 3 content is imported as it is,
/// 4 items in total).
///
/// Pure UI migration: The installation switch/Shizuku status fields and methods of the original
/// "APK Installation Settings" subpage are migrated to this State (the "Silent Installation" switch
/// is disabled when Root/Shizuku is not obtained; the "Security Scan" switch opens the
/// configuration page, and after returning, click whether the Key has been configured to
/// synchronize the disk placement). The semantics of reading and writing remain unchanged.
class _ApkInstallGroupScreen extends StatefulWidget {
  const _ApkInstallGroupScreen();

  @override
  State<_ApkInstallGroupScreen> createState() => _ApkInstallGroupScreenState();
}

class _ApkInstallGroupScreenState extends State<_ApkInstallGroupScreen> {
  // —— The following fields and methods are migrated from the original _GeneralSettingsScreenState ("APK Installation" section) ——
  bool _silentInstall = false;
  bool _keepApk = false;
  bool _securityScan = false;
  bool _useExternalInstaller = false;
  RootShizukuStatus? _status;

  @override
  void initState() {
    super.initState();
    _silentInstall = PreferencesService.getSilentInstall();
    _keepApk = PreferencesService.getKeepApkAfterInstall();
    // The scan switch is independent of the API Key: turning off the switch only disables scanning and does not clear the Key
    _securityScan = PreferencesService.getVirusTotalScanEnabled();
    // APK Opening method: 'builtin' (built-in installer) / 'chooser' (system selector, handed over to third-party installer)
    _useExternalInstaller = PreferencesService.getApkOpenMode() == 'chooser';
    _loadStatus();
  }

  Future<void> _loadStatus() async {
    final status = await RootShizukuService.checkStatus();
    if (mounted) setState(() => _status = status);
  }

  bool get _canSilentInstall {
    final s = _status;
    if (s == null) return false;
    return s.isRootAvailable || (s.isShizukuAvailable && s.shizukuPermissionGranted);
  }

  Future<void> _setSilentInstall(bool val) async {
    setState(() => _silentInstall = val);
    await PreferencesService.saveSilentInstall(val);
  }

  Future<void> _setKeepApk(bool val) async {
    setState(() => _keepApk = val);
    await PreferencesService.saveKeepApkAfterInstall(val);
  }

  /// "Safe Scan" switch: When it is turned on, it always enters the configuration page (even if the
  /// Key has been configured, it can be reconfigured/modified). After returning, it depends on
  /// whether the Key is configured to decide whether to enable scanning; when it is turned off, it
  /// only disables scanning and does not clear the API Key (Key is retained persistently).
  Future<void> _onSecurityScanChanged(bool val) async {
    if (val) {
      final enabled = await _openVirusTotalConfigAndSync(context);
      if (mounted) setState(() => _securityScan = enabled);
    } else {
      await PreferencesService.saveVirusTotalScanEnabled(false);
      if (mounted) setState(() => _securityScan = false);
    }
  }

  /// Click on the entry body: enter the configuration page to reconfigure the Key (without changing
  /// the switch status), and then synchronize the switch after returning.
  Future<void> _openSecurityScanConfig() async {
    final enabled = await _openVirusTotalConfigAndSync(context);
    if (mounted) setState(() => _securityScan = enabled);
  }

  Future<void> _setUseExternalInstaller(bool val) async {
    setState(() => _useExternalInstaller = val);
    await PreferencesService.saveApkOpenMode(val ? 'chooser' : 'builtin');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    // "Navigation bar permanent on other pages" access (see the same package of GeneralSettingsScreen for details).
    return PersistentNavBarScope(
      child: Scaffold(
      appBar: AppBar(
        title: Text(L10n.of(context).vt_install_settings_title),
        leading: const CircledBackButton(),
      ),
      body: SafeArea(
        child: ListView(
          physics: const BouncingScrollPhysics(),
          padding: EdgeInsets.only(top: 16, left: 16, right: 16, bottom: MediaQuery.paddingOf(context).bottom + 16),
          children: [
            // Silent installation: Root or Shizuku permissions are required. If not obtained, the switch is disabled.
            // (Consistent with atomic page enabled: _canSilentInstall), the entry body cannot be clicked.
            SettingsTile(
              icon: Icons.install_mobile_rounded,
              title: L10n.of(context).vt_silent_install,
              subtitle: _canSilentInstall ? L10n.of(context).vt_silent_install_ready : L10n.of(context).vt_silent_install_requires,
              trailing: Transform.scale(
                scale: 0.85,
                child: Switch(
                  value: _silentInstall,
                  activeColor: theme.colorScheme.primary,
                  onChanged: _canSilentInstall ? _setSilentInstall : null,
                ),
              ),
              trailingInteractive: true,
            ),
            SettingsTile(
              icon: Icons.save_alt_rounded,
              title: L10n.of(context).vt_keep_apk,
              subtitle: L10n.of(context).vt_keep_apk_desc,
              trailing: Transform.scale(
                scale: 0.85,
                child: Switch(
                  value: _keepApk,
                  activeColor: theme.colorScheme.primary,
                  onChanged: _setKeepApk,
                ),
              ),
              onTap: () => _setKeepApk(!_keepApk),
            ),
            // Security Scan (VirusTotal): Switch to open the Always Advanced Configuration page, and then press whether it is configured after returning
            // Key decides to enable it; click the entry body to enter the configuration page to reconfigure (the switch status will not be changed).
            SettingsTile(
              icon: Icons.security_rounded,
              title: L10n.of(context).vt_settings_title,
              subtitle: L10n.of(context).vt_settings_subtitle,
              trailing: Transform.scale(
                scale: 0.85,
                child: Switch(
                  value: _securityScan,
                  activeColor: theme.colorScheme.primary,
                  onChanged: _onSecurityScanChanged,
                ),
              ),
              trailingInteractive: true,
              onTap: _openSecurityScanConfig,
            ),
            SettingsTile(
              icon: Icons.open_in_new_rounded,
              title: L10n.of(context).apk_open_mode_title,
              subtitle: L10n.of(context).apk_open_mode_desc,
              trailing: Transform.scale(
                scale: 0.85,
                child: Switch(
                  value: _useExternalInstaller,
                  activeColor: theme.colorScheme.primary,
                  onChanged: _setUseExternalInstaller,
                ),
              ),
              onTap: () => _setUseExternalInstaller(!_useExternalInstaller),
            ),
          ],
        ),
      ),
      ),
    );
  }
}


// ----------------------------------------------------
// Global Helper Labels & Dialogs for Themes & Settings
// ----------------------------------------------------

String _getAccentColorLabel(BuildContext context, String option) {
  switch (option) {
    case 'orange': return L10n.of(context).msg05cff3ad;
    case 'purple': return L10n.of(context).msg5ed35657;
    case 'green': return L10n.of(context).ui_emerald_green;
    case 'red': return L10n.of(context).ui_deep_red;
    case 'gold': return L10n.of(context).msge74a7283;
    case 'pink': return L10n.of(context).msg3904ba87;
    case 'sapphire': return L10n.of(context).msgd58d230a;
    case 'forest': return L10n.of(context).msg508b005e;
    case 'peach': return L10n.of(context).msgefdde083;
    case 'blue':
    default:
      return L10n.of(context).msg628e73a9;
  }
}

String _getFolderIconLabel(BuildContext context, String option) {
  switch (option) {
    case 'solid': return L10n.of(context).msg8244d240;
    case 'rounded': return L10n.of(context).msgf08d9b15;
    case 'special': return L10n.of(context).msge5fba3dd;
    case 'snippet': return L10n.of(context).msgfe4254dc;
    case 'outlined': return L10n.of(context).msg84719fd5;
    case 'broken':
    default:
      return L10n.of(context).z3nf1134;
  }
}

String _getAppIconLabel(BuildContext context, String option) {
  switch (option) {
    case 'custom': return L10n.of(context).msg7372dc9f;
    case 'classic2': return L10n.of(context).app_icon_classic2;
    case 'classic3': return L10n.of(context).app_icon_classic3;
    case 'classic4': return L10n.of(context).app_icon_classic4;
    case 'cyberpunk': return L10n.of(context).app_icon_cyberpunk;
    case 'glassmorphism': return L10n.of(context).app_icon_glassmorphism;
    case '3d_gradient': return L10n.of(context).app_icon_3d_gradient;
    case 'glossy_blue': return L10n.of(context).app_icon_glossy_blue;
    case 'm3_expressive': return L10n.of(context).app_icon_m3_expressive;
    case 'minimal_flat': return L10n.of(context).app_icon_minimal_flat;
    case 'neumorphism': return L10n.of(context).app_icon_neumorphism;
    case 'default':
    default:
      return L10n.of(context).msg3004e40a;
  }
}

String _getFontFamilyLabel(BuildContext context, String option) {
  switch (option) {
    case 'system': return L10n.of(context).ui_follow_system_font;
    case 'nothing': return L10n.of(context).msgc540e940;
    case 'custom': return L10n.of(context).msg9d7001d9;
    case 'default':
    default:
      return L10n.of(context).msgc2f5e9e4;
  }
}

void _showDefaultHomeDialog(BuildContext context, FileManagerProvider fileManager) {
  final theme = Theme.of(context);
  showModalBottomSheet(
    context: context,
    backgroundColor: theme.scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(width: 36, height: 4,
                decoration: BoxDecoration(color: theme.colorScheme.onSurface.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(2)),
              ),
            ),
            const SizedBox(height: 20),
            Text(L10n.of(context).msga432d127, style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            Text(L10n.of(context).msgfe76ae54, style: TextStyle(fontSize: 13, color: theme.colorScheme.onSurface.withValues(alpha: 0.5))),
            const SizedBox(height: 20),
            _buildSelectionTile(
              ctx, theme, Broken.category, L10n.of(context).msg226fc6ae, L10n.of(context).msg8af2412a,
              selected: !fileManager.defaultToBrowseScreen,
              onTap: () { Navigator.pop(ctx); fileManager.setDefaultToBrowseScreen(false); },
            ),
            const SizedBox(height: 8),
            _buildSelectionTile(
              ctx, theme, Broken.folder_open, L10n.of(context).msg2c8a394a, L10n.of(context).msg245c3258,
              selected: fileManager.defaultToBrowseScreen,
              onTap: () { Navigator.pop(ctx); fileManager.setDefaultToBrowseScreen(true); },
            ),
          ],
        ),
      );
    },
  );
}

String _getCurrentLocaleName(BuildContext context, String locale) {
  switch (locale) {
    case 'system': return L10n.of(context).ui_follow_system;
    default: return 'English';
  }
}

void _showLanguagePickerDialog(BuildContext context) {
  final theme = Theme.of(context);
  final currentLocale = PreferencesService.getAppLocale();
  showModalBottomSheet(
    context: context,
    backgroundColor: theme.scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) {
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8.0),
                child: Text(
                  currentLocale == 'en' ? 'Language' : L10n.of(context).ui_language,
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold, fontSize: 18),
                ),
              ),
              const SizedBox(height: 16),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _buildLanguageOption(ctx, theme, currentLocale, 'system', L10n.of(context).ui_follow_system, 'Auto / System'),
                      _buildLanguageOption(ctx, theme, currentLocale, 'en', 'English', 'English'),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

Widget _buildLanguageOption(BuildContext context, ThemeData theme, String currentLocale, String localeCode, String nativeName, String englishName) {
  final isSelected = currentLocale == localeCode;
  return Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Material(
      color: isSelected ? theme.colorScheme.primary.withValues(alpha: 0.1) : theme.colorScheme.surface,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () {
          if (currentLocale != localeCode) {
            PreferencesService.saveAppLocale(localeCode);
            appStateKey.currentState?.setLocale(localeCode);
          }
          Navigator.pop(context);
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          decoration: BoxDecoration(
            border: Border.all(
              color: isSelected ? theme.colorScheme.primary.withValues(alpha: 0.3) : theme.colorScheme.onSurface.withValues(alpha: 0.08),
            ),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      nativeName,
                      style: TextStyle(
                        fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                        fontSize: 16,
                        color: isSelected ? theme.colorScheme.primary : theme.colorScheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      englishName,
                      style: TextStyle(
                        fontSize: 13,
                        color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                      ),
                    ),
                  ],
                ),
              ),
              if (isSelected) Icon(Icons.check_circle, color: theme.colorScheme.primary),
            ],
          ),
        ),
      ),
    ),
  );
}

// (The range selection dialog of the "Multi-tab" switch has been moved to "Browse Page Settings"
// toggleMultiTabsWithScope for browse_settings_screen.dart.)

void _showSwipeModeDialog(BuildContext context, FileManagerProvider fileManager) {
  final theme = Theme.of(context);
  showModalBottomSheet(
    context: context,
    backgroundColor: theme.scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(width: 36, height: 4,
                decoration: BoxDecoration(color: theme.colorScheme.onSurface.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(2)),
              ),
            ),
            const SizedBox(height: 20),
            Text(L10n.of(context).msgd48a082d, style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            Text(L10n.of(context).msg4439669d, style: TextStyle(fontSize: 13, color: theme.colorScheme.onSurface.withValues(alpha: 0.5))),
            const SizedBox(height: 20),
            _buildSelectionTile(
              ctx, theme, Broken.arrow_swap, L10n.of(context).msgaac01f32, L10n.of(context).msg46978666,
              selected: fileManager.swipeMode == 'single',
              onTap: () { Navigator.pop(ctx); fileManager.setSwipeMode('single'); },
            ),
            const SizedBox(height: 8),
            _buildSelectionTile(
              ctx, theme, Broken.arrow_swap_horizontal, L10n.of(context).msgbc9bf336, L10n.of(context).msg563871d3,
              selected: fileManager.swipeMode == 'dual',
              onTap: () { Navigator.pop(ctx); fileManager.setSwipeMode('dual'); },
            ),
          ],
        ),
      );
    },
  );
}

// (The original "Navigation Bar" entry function _showNavBarDialog has been cancelled: the top level of the main list
// The "Navigation Bar and Bottom Bar" entrance and search state entries directly call NavBarSettingsSheet.show.)

Widget _buildSelectionTile(
  BuildContext ctx, ThemeData theme, IconData icon, String title, String subtitle, {
  required bool selected,
  required VoidCallback onTap,
}) {
  return InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(14),
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: selected ? theme.colorScheme.primary.withValues(alpha: 0.08) : theme.colorScheme.surface.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: selected ? theme.colorScheme.primary.withValues(alpha: 0.4) : theme.colorScheme.outline.withValues(alpha: 0.1),
          width: selected ? 1.5 : 1,
        ),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: selected ? theme.colorScheme.primary.withValues(alpha: 0.15) : theme.colorScheme.onSurface.withValues(alpha: 0.05),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(icon, size: 20, color: selected ? theme.colorScheme.primary : theme.colorScheme.onSurface.withValues(alpha: 0.5)),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: selected ? theme.colorScheme.primary : theme.colorScheme.onSurface)),
                const SizedBox(height: 2),
                Text(subtitle, style: TextStyle(fontSize: 11.5, color: theme.colorScheme.onSurface.withValues(alpha: 0.5))),
              ],
            ),
          ),
          if (selected)
            Icon(Broken.tick_circle, size: 22, color: theme.colorScheme.primary),
        ],
      ),
    ),
  );
}

void _showThemePickerDialog(BuildContext context, FileManagerProvider fileManager, ThemeData theme) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: theme.scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) {
      final current = fileManager.accentColorOption;
      final options = [
        {'key': 'blue', 'name': L10n.of(context).msg628e73a9, 'color': Color(0xFF369FE7)},
        {'key': 'orange', 'name': L10n.of(context).msg05cff3ad, 'color': Color(0xFFFF6D00)},
        {'key': 'purple', 'name': L10n.of(context).msg5ed35657, 'color': Color(0xFF8E24AA)},
        {'key': 'green', 'name': L10n.of(context).ui_emerald_green, 'color': const Color(0xFF03FCE3)},
        {'key': 'red', 'name': L10n.of(context).ui_deep_red, 'color': const Color(0xFFD50000)},
        {'key': 'gold', 'name': L10n.of(context).msge74a7283, 'color': Color(0xFFFFD600)},
        {'key': 'pink', 'name': L10n.of(context).msg3904ba87, 'color': Color(0xFFFF2E93)},
        {'key': 'sapphire', 'name': L10n.of(context).msgd58d230a, 'color': Color(0xFF0F52BA)},
        {'key': 'forest', 'name': L10n.of(context).msg508b005e, 'color': Color(0xFFA9FC03)},
        {'key': 'peach', 'name': L10n.of(context).msgefdde083, 'color': Color(0xFFFF7F50)},
      ];

      return SafeArea(
        child: Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(ctx).viewInsets.bottom,
          ),
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(width: 40, height: 4, decoration: BoxDecoration(color: Colors.grey.withValues(alpha: 0.3), borderRadius: BorderRadius.circular(2))),
                  ),
                  const SizedBox(height: 16),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8.0),
                    child: Text(L10n.of(context).msgca71ac0c, style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold)),
                  ),
                  const SizedBox(height: 16),
                  ListView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: options.length,
                    itemBuilder: (_, i) {
                      final opt = options[i];
                      final key = opt['key'] as String;
                      final name = opt['name'] as String;
                      final color = opt['color'] as Color;
                      final isSelected = current == key;

                      return ListTile(
                        leading: Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: color,
                            shape: BoxShape.circle,
                          ),
                          child: isSelected ? const Icon(Icons.check, color: Colors.white, size: 20) : null,
                        ),
                        title: Text(name, style: TextStyle(fontWeight: isSelected ? FontWeight.bold : FontWeight.normal)),
                        trailing: isSelected ? Icon(Icons.radio_button_checked, color: theme.colorScheme.primary) : const Icon(Icons.radio_button_unchecked, color: Colors.grey),
                        onTap: () {
                          fileManager.setAccentColorOption(key);
                          Navigator.pop(ctx);
                        },
                      );
                    },
                  ),
                  const Divider(height: 1),
                  const SizedBox(height: 8),
                  // Custom theme color button
                  ListTile(
                    leading: Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: current == 'custom' ? PreferencesService.getCustomAccentColor() : theme.colorScheme.primary.withValues(alpha: 0.15),
                        shape: BoxShape.circle,
                        border: Border.all(color: theme.colorScheme.primary.withValues(alpha: 0.3), width: 1.5),
                      ),
                      child: Icon(
                        Icons.colorize,
                        color: current == 'custom' ? Colors.white : theme.colorScheme.primary,
                        size: 20,
                      ),
                    ),
                    title: Text(
                      L10n.of(context).ui_custom_theme,
                      style: TextStyle(fontWeight: current == 'custom' ? FontWeight.bold : FontWeight.normal),
                    ),
                    subtitle: current == 'custom'
                        ? Text('#${PreferencesService.getCustomAccentColor().value.toRadixString(16).toUpperCase().padLeft(8, '0').substring(2)}', style: TextStyle(fontSize: 11, color: Colors.grey))
                        : null,
                    trailing: current == 'custom' ? Icon(Icons.radio_button_checked, color: theme.colorScheme.primary) : const Icon(Icons.chevron_right, color: Colors.grey),
                    onTap: () {
                      Navigator.pop(ctx);
                      _showCustomColorPickerDialog(context, fileManager, theme);
                    },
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

void _showCustomColorPickerDialog(BuildContext context, FileManagerProvider fileManager, ThemeData theme) {
  final initialColor = PreferencesService.getCustomAccentColor();
  double r = initialColor.red.toDouble();
  double g = initialColor.green.toDouble();
  double b = initialColor.blue.toDouble();

  final presetColors = [
    const Color(0xFFE91E63), const Color(0xFFFF5722), const Color(0xFFFF9800),
    const Color(0xFFFFC107), const Color(0xFFFFEB3B), const Color(0xFFCDDC39),
    const Color(0xFF8BC34A), const Color(0xFF4CAF50), const Color(0xFF009688),
    const Color(0xFF00BCD4), const Color(0xFF03A9F4), const Color(0xFF2196F3),
    const Color(0xFF3F51B5), const Color(0xFF673AB7), const Color(0xFF9C27B0),
    const Color(0xFF000000), const Color(0xFFFFFFFF), const Color(0xFF795548),
  ];

  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: theme.scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) {
      Color currentColor = Color.fromARGB(255, r.round(), g.round(), b.round());
      return StatefulBuilder(
        builder: (ctx, setState) {
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(width: 40, height: 4, decoration: BoxDecoration(color: Colors.grey.withValues(alpha: 0.3), borderRadius: BorderRadius.circular(2))),
                  ),
                  const SizedBox(height: 16),
                  Text(L10n.of(context).ui_custom_theme, style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 16),
                  // Color preview
                  Center(
                    child: Container(
                      width: 80,
                      height: 80,
                      decoration: BoxDecoration(
                        color: currentColor,
                        shape: BoxShape.circle,
                        border: Border.all(color: theme.colorScheme.onSurface.withValues(alpha: 0.2), width: 2),
                        boxShadow: [BoxShadow(color: currentColor.withValues(alpha: 0.4), blurRadius: 12, spreadRadius: 2)],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Center(
                    child: Text('#${currentColor.value.toRadixString(16).toUpperCase().padLeft(8, '0').substring(2)}', style: TextStyle(fontSize: 13, color: Colors.grey, fontFamily: 'monospace')),
                  ),
                  const SizedBox(height: 20),
                  // Default color
                  Text(L10n.of(context).ui_preset_colors, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: theme.colorScheme.onSurface.withValues(alpha: 0.7))),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: presetColors.map((color) {
                      final isSelected = color.value == currentColor.value;
                      return GestureDetector(
                        onTap: () {
                          setState(() {
                            r = color.red.toDouble();
                            g = color.green.toDouble();
                            b = color.blue.toDouble();
                            currentColor = color;
                          });
                        },
                        child: Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: color,
                            shape: BoxShape.circle,
                            border: isSelected ? Border.all(color: theme.colorScheme.primary, width: 3) : Border.all(color: theme.colorScheme.onSurface.withValues(alpha: 0.15), width: 1),
                          ),
                          child: isSelected ? const Icon(Icons.check, color: Colors.white, size: 18) : null,
                        ),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 20),
                  // RGB Slider
                  _buildColorSlider('R', r, Colors.red, (val) => setState(() { r = val; currentColor = Color.fromARGB(255, val.round(), g.round(), b.round()); })),
                  _buildColorSlider('G', g, Colors.green, (val) => setState(() { g = val; currentColor = Color.fromARGB(255, r.round(), val.round(), b.round()); })),
                  _buildColorSlider('B', b, Colors.blue, (val) => setState(() { b = val; currentColor = Color.fromARGB(255, r.round(), g.round(), val.round()); })),
                  const SizedBox(height: 24),
                  // Confirm button
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: currentColor,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed: () async {
                        await PreferencesService.saveCustomAccentColor(currentColor);
                        if (fileManager.accentColorOption != 'custom') {
                          fileManager.setAccentColorOption('custom');
                        } else {
                          fileManager.notifyListeners();
                        }
                        if (ctx.mounted) Navigator.pop(ctx);
                      },
                      child: Text(L10n.of(context).ui_confirm, style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    },
  );
}

Widget _buildColorSlider(String label, double value, Color color, ValueChanged<double> onChanged) {
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      children: [
        SizedBox(
          width: 24,
          child: Text(label, style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: color)),
        ),
        Expanded(
          child: Slider(
            value: value,
            min: 0,
            max: 255,
            divisions: 255,
            activeColor: color,
            inactiveColor: color.withValues(alpha: 0.2),
            onChanged: onChanged,
          ),
        ),
        SizedBox(
          width: 36,
          child: Text(value.round().toString(), style: const TextStyle(fontSize: 12, fontFamily: 'monospace')),
        ),
      ],
    ),
  );
}

void _showFolderIconPickerDialog(BuildContext context, FileManagerProvider fileManager, ThemeData theme) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: theme.scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) {
      final current = fileManager.folderIconOption;
      final options = [
        {'key': 'solid', 'name': L10n.of(context).msg8244d240, 'icon': Icons.folder},
        {'key': 'broken', 'name': L10n.of(context).z3nf1134, 'icon': Broken.folder},
        {'key': 'rounded', 'name': L10n.of(context).msgf08d9b15, 'icon': Icons.folder_rounded},
        {'key': 'special', 'name': L10n.of(context).msge5fba3dd, 'icon': Icons.folder_special_rounded},
        {'key': 'snippet', 'name': L10n.of(context).msgfe4254dc, 'icon': Icons.snippet_folder_rounded},
        {'key': 'outlined', 'name': L10n.of(context).msg84719fd5, 'icon': Icons.folder_outlined},
      ];

      return SafeArea(
        child: Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(ctx).viewInsets.bottom,
          ),
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(width: 40, height: 4, decoration: BoxDecoration(color: Colors.grey.withValues(alpha: 0.3), borderRadius: BorderRadius.circular(2))),
                  ),
                  const SizedBox(height: 16),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8.0),
                    child: Text(L10n.of(context).msg732630c1, style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold)),
                  ),
                  const SizedBox(height: 16),
                  ListView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: options.length,
                    itemBuilder: (_, i) {
                      final opt = options[i];
                      final key = opt['key'] as String;
                      final name = opt['name'] as String;
                      final icon = opt['icon'] as IconData;
                      final isSelected = current == key;

                      return ListTile(
                        leading: Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: isSelected ? theme.colorScheme.primary : theme.colorScheme.primary.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(icon, color: isSelected ? theme.colorScheme.onPrimary : theme.colorScheme.primary, size: 20),
                        ),
                        title: Text(name, style: TextStyle(fontWeight: isSelected ? FontWeight.bold : FontWeight.normal)),
                        trailing: isSelected ? Icon(Icons.radio_button_checked, color: theme.colorScheme.primary) : const Icon(Icons.radio_button_unchecked, color: Colors.grey),
                        onTap: () {
                          fileManager.setFolderIconOption(key);
                          Navigator.pop(ctx);
                        },
                      );
                    },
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

void _showCategoryIconShapePickerDialog(BuildContext context, FileManagerProvider fileManager, ThemeData theme) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: theme.scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) {
      final current = fileManager.categoryIconShape;
      final options = [
        {'key': 'circle', 'name': L10n.of(context).ui_circle, 'icon': Broken.sun_fog},
        {'key': 'square', 'name': L10n.of(context).ui_square, 'icon': Broken.stop},
      ];

      return SafeArea(
        child: Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(ctx).viewInsets.bottom,
          ),
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(width: 40, height: 4, decoration: BoxDecoration(color: Colors.grey.withValues(alpha: 0.3), borderRadius: BorderRadius.circular(2))),
                  ),
                  const SizedBox(height: 16),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8.0),
                    child: Text(L10n.of(context).msgc337ecfa, style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold)),
                  ),
                  const SizedBox(height: 16),
                  ListView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: options.length,
                    itemBuilder: (_, i) {
                      final opt = options[i];
                      final key = opt['key'] as String;
                      final name = opt['name'] as String;
                      final icon = opt['icon'] as IconData;
                      final isSelected = current == key;

                      return ListTile(
                        leading: Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: isSelected ? theme.colorScheme.primary : theme.colorScheme.primary.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(icon, color: isSelected ? theme.colorScheme.onPrimary : theme.colorScheme.primary, size: 20),
                        ),
                        title: Text(name, style: TextStyle(fontWeight: isSelected ? FontWeight.bold : FontWeight.normal)),
                        trailing: isSelected ? Icon(Icons.radio_button_checked, color: theme.colorScheme.primary) : const Icon(Icons.radio_button_unchecked, color: Colors.grey),
                        onTap: () {
                          fileManager.setCategoryIconShape(key);
                          Navigator.pop(ctx);
                        },
                      );
                    },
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

void _showAppIconPickerDialog(BuildContext context, FileManagerProvider fileManager, ThemeData theme) {
  final rootContext = context;
  showGeneralDialog(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'App Icon Picker',
    barrierColor: Colors.black.withValues(alpha: 0.55),
    transitionDuration: const Duration(milliseconds: 250),
    pageBuilder: (dialogContext, anim1, anim2) => const SizedBox.shrink(),
    transitionBuilder: (dialogContext, anim1, anim2, child) {
      return ScaleTransition(
        scale: CurvedAnimation(parent: anim1, curve: Curves.easeOutBack),
        child: FadeTransition(
          opacity: anim1,
          child: AnimatedBuilder(
            animation: fileManager,
            builder: (context, child) {
              return AlertDialog(
                backgroundColor: theme.colorScheme.surface,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                title: Row(
                  children: [
                    Icon(Broken.category, color: theme.colorScheme.primary, size: 26),
                    const SizedBox(width: 12),
                    Text(L10n.of(context).msgf18bc3d9, style: TextStyle(fontWeight: FontWeight.bold)),
                  ],
                ),
                content: SizedBox(
                  width: double.maxFinite,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        L10n.of(context).logo,
                        style: TextStyle(fontSize: 13, height: 1.3, color: Colors.grey),
                      ),
                      const SizedBox(height: 20),
                      Flexible(
                        child: SingleChildScrollView(
                          child: GridView.count(
                            shrinkWrap: true,
                            physics: const NeverScrollableScrollPhysics(),
                            crossAxisCount: 2,
                            crossAxisSpacing: 12,
                            mainAxisSpacing: 12,
                            childAspectRatio: 0.85,
                            children: [
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'default',
                                title: L10n.of(context).app_icon_blue_gold,
                                imagePath: 'assets/logo/zf_blue_gold.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'original',
                                title: L10n.of(context).app_icon_original,
                                imagePath: 'assets/logo/zf_Classic1.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'classic2',
                                title: L10n.of(context).app_icon_classic2,
                                imagePath: 'assets/logo/zf_Classic2.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'classic3',
                                title: L10n.of(context).app_icon_classic3,
                                imagePath: 'assets/logo/zf_Classic3.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'cyberpunk',
                                title: L10n.of(context).app_icon_cyberpunk,
                                imagePath: 'assets/logo/zf_cyberpunk.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'glassmorphism',
                                title: L10n.of(context).app_icon_glassmorphism,
                                imagePath: 'assets/logo/zf_glassmorphism.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'm3_expressive',
                                title: L10n.of(context).app_icon_m3_expressive,
                                imagePath: 'assets/logo/zf_m3_expressive_3.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'minimal_flat',
                                title: L10n.of(context).app_icon_minimal_flat,
                                imagePath: 'assets/logo/zf_minimal_flat.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'neumorphism',
                                title: L10n.of(context).app_icon_neumorphism,
                                imagePath: 'assets/logo/zf_neumorphism.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'classic4',
                                title: L10n.of(context).app_icon_classic4,
                                imagePath: 'assets/logo/zf_classic4.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: '3d_gradient',
                                title: L10n.of(context).app_icon_3d_gradient,
                                imagePath: 'assets/logo/zf_3d_gradient.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'glossy_blue',
                                title: L10n.of(context).app_icon_glossy_blue,
                                imagePath: 'assets/logo/zf_glossy_blue.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'paper_gray',
                                title: L10n.of(context).app_icon_paper_gray,
                                imagePath: 'assets/logo/zf_paper_gray.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'metal_frost',
                                title: L10n.of(context).app_icon_metal_frost,
                                imagePath: 'assets/logo/zf_metal_frost.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'blue_folder',
                                title: L10n.of(context).app_icon_blue_folder,
                                imagePath: 'assets/logo/zf_blue_folder.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'blue_folder_white',
                                title: L10n.of(context).app_icon_blue_folder_white,
                                imagePath: 'assets/logo/zf_blue_folder_white.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'blue_folder_gradient',
                                title: L10n.of(context).app_icon_blue_folder_gradient,
                                imagePath: 'assets/logo/zf_blue_folder_gradient.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'deep_blue_gold',
                                title: L10n.of(context).app_icon_deep_blue_gold,
                                imagePath: 'assets/logo/zf_deep_blue_gold.webp',
                              ),
                              _buildIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                id: 'sunset_zf',
                                title: L10n.of(context).app_icon_sunset_zf,
                                imagePath: 'assets/logo/zf_sunset_zf.webp',
                              ),
                              _buildCustomIconOptionCard(
                                context,
                                fileManager,
                                theme,
                                rootContext,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: Text(L10n.of(context).ui_close),
                  ),
                ],
              );
        },
      ),
    ),
  );
},
);
}

Widget _buildIconOptionCard(
  BuildContext context,
  FileManagerProvider fileManager,
  ThemeData theme, {
  required String id,
  required String title,
  required String imagePath,
}) {
  final isSelected = fileManager.activeAppIcon == id;

  return Card(
    color: isSelected ? theme.colorScheme.primaryContainer.withValues(alpha: 0.4) : theme.colorScheme.surfaceVariant.withValues(alpha: 0.15),
    elevation: 0,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(16),
      side: BorderSide(
        color: isSelected ? theme.colorScheme.primary : theme.dividerColor.withValues(alpha: 0.08),
        width: isSelected ? 2.0 : 1.0,
      ),
    ),
    child: InkWell(
      onTap: () async {
        final ok = await fileManager.setActiveAppIcon(id);
        if (!context.mounted) return;
        // No prompt will appear when the switch fails (native rejection, such as alias not declared in AndroidManifest.xml):
        // The selected state has been rolled back by the provider, and popping up "Switched" again is misleading.
        if (!ok) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).title(title)),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 2),
          ),
        );
      },
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.all(8.0),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Image.asset(
                imagePath,
                width: 56,
                height: 56,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Container(
                  width: 56,
                  height: 56,
                  color: Colors.grey.withValues(alpha: 0.2),
                  child: const Icon(Icons.broken_image, size: 24),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              title,
              style: TextStyle(
                fontSize: 12,
                fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                color: isSelected ? theme.colorScheme.primary : theme.colorScheme.onSurface,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    ),
  );
}

Widget _buildCustomIconOptionCard(
  BuildContext context,
  FileManagerProvider fileManager,
  ThemeData theme,
  BuildContext rootContext,
) {
  return StatefulBuilder(
    builder: (context, setState) {
      final customIconPath = PreferencesService.getCustomAppIconPath();
      final hasCustomIcon = customIconPath != null && File(customIconPath).existsSync();
      final isSelected = fileManager.activeAppIcon == 'custom';

      return Card(
        color: isSelected ? theme.colorScheme.primaryContainer.withValues(alpha: 0.4) : theme.colorScheme.surfaceVariant.withValues(alpha: 0.15),
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(
            color: isSelected ? theme.colorScheme.primary : theme.dividerColor.withValues(alpha: 0.08),
            width: isSelected ? 2.0 : 1.0,
          ),
        ),
        child: InkWell(
          onTap: () async {
            // Already have a picture → directly pop up the "Add to Desktop" panel (pictures can be changed in the panel);
            // There is no picture yet → Select the picture first, and the panel will pop up after success.
            if (!hasCustomIcon) {
              final saved = await _pickAndSaveCustomIcon(context, rootContext);
              if (saved == null) return;
              setState(() {});
            }
            await fileManager.setActiveAppIcon('custom');
            setState(() {});
            // First close the icon selection dialog, and then pop up the panel on the settings page
            if (context.mounted) Navigator.of(context).pop();
            await Future.delayed(const Duration(milliseconds: 150));
            if (!rootContext.mounted) return;
            await _showAddToHomeSheet(
              rootContext: rootContext,
              fileManager: fileManager,
              theme: theme,
              refreshCard: setState,
            );
          },
          borderRadius: BorderRadius.circular(16),
          child: Padding(
            padding: const EdgeInsets.all(8.0),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: hasCustomIcon
                      ? Image(
                          image: imageProviderForFile(
                            File(customIconPath),
                            cacheWidth: 168,
                          ),
                          width: 56,
                          height: 56,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => _buildCustomIconPlaceholder(theme),
                        )
                      : _buildCustomIconPlaceholder(theme),
                ),
                const SizedBox(height: 8),
                Text(
                  hasCustomIcon ? L10n.of(context).msg_custom_shortcut : L10n.of(context).msg_add_custom_shortcut,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                    color: isSelected ? theme.colorScheme.primary : theme.colorScheme.onSurface,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

Widget _buildCustomIconPlaceholder(ThemeData theme) {
  return Container(
    width: 56,
    height: 56,
    decoration: BoxDecoration(
      color: theme.colorScheme.primary.withValues(alpha: 0.1),
      borderRadius: BorderRadius.circular(12),
      border: Border.all(
        color: theme.colorScheme.primary.withValues(alpha: 0.3),
        width: 1.5,
        style: BorderStyle.solid,
      ),
    ),
    child: Icon(
      Broken.add_square,
      size: 24,
      color: theme.colorScheme.primary,
    ),
  );
}

/// Select the picture → Land to the application private directory → Remember the path.
///
/// Returns the saved image path; returns null when the user cancels or the verification fails. The
/// reason for making a copy: external images may be deleted/moved at any time, and the icons and
/// widgets added to the desktop all rely on this private copy.
Future<String?> _pickAndSaveCustomIcon(
  BuildContext pickerContext,
  BuildContext rootContext,
) async {
  final result = await InternalFilePickerScreen.show(
    pickerContext,
    rootPath: '/storage/emulated/0',
  );

  if (result == null || result.isEmpty) {
    debugPrint('Custom icon picker: cancelled or empty result');
    return null;
  }

  final selectedPath = result.first;
  debugPrint('Custom icon picker: selected $selectedPath');
  final ext = p.extension(selectedPath).toLowerCase();
  const validExts = ['.png', '.jpg', '.jpeg', '.webp'];

  // Passing a value function instead of a string: fetching L10n after await will cause the context to cross the asynchronous gap.
  // It is safer to put L10n.of inside the mounted guard to obtain the value.
  void toast(String Function(L10n l10n) build) {
    if (!rootContext.mounted) return;
    ScaffoldMessenger.of(rootContext).showSnackBar(
      SnackBar(
        content: Text(build(L10n.of(rootContext))),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  if (!validExts.contains(ext)) {
    debugPrint('Custom icon picker: invalid extension $ext');
    toast((l10n) => l10n.pngjpgwebp);
    return null;
  }

  final file = File(selectedPath);
  if (!await file.exists()) {
    debugPrint('Custom icon picker: selected file does not exist');
    toast((l10n) => l10n.msg_shortcut_failed);
    return null;
  }

  try {
    // Use getApplicationDocumentsDirectory() to copy to the application private directory to ensure native
    // (Shortcut/Widget) The path read is always available.
    final appDir = await getApplicationDocumentsDirectory();
    final customDir = await Directory(p.join(appDir.path, 'custom_icons')).create(recursive: true);
    final destPath = p.join(customDir.path, 'custom_app_icon.png');
    debugPrint('Custom icon picker: copying to $destPath');
    await file.copy(destPath);
    await Future.delayed(const Duration(milliseconds: 100)); // Waiting for placement
    await PreferencesService.saveCustomAppIconPath(destPath);
    debugPrint('Custom icon picker: saved path to preferences');
    return destPath;
  } catch (e, stack) {
    debugPrint('Custom icon picker error: $e');
    debugPrint('$stack');
    toast((l10n) => l10n.e12(e));
    return null;
  }
}

/// "Add to Desktop" panel: Shortcuts/Desktop Widgets/Change Picture.
///
/// Why two channels are needed: Android’s desktop **main icon** can only be a compile-time resource packaged into APK.
/// The system does not API allow replacing it with a runtime image, so "Replace app icon with exported image" can only
/// This is achieved by adding a new entrance drawn with the image on the desktop:
/// - Shortcut: Image directly serves as the icon, which is visually closest to "Change Icon", but some ROM will be disabled;
/// - 1×1 widget: drawn by the launcher, common to all launchers, used as a back-up.
Future<void> _showAddToHomeSheet({
  required BuildContext rootContext,
  required FileManagerProvider fileManager,
  required ThemeData theme,
  required StateSetter refreshCard,
}) async {
  await showModalBottomSheet<void>(
    context: rootContext,
    backgroundColor: theme.scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (sheetContext) {
      final l10n = L10n.of(sheetContext);

      Widget option({
        required IconData icon,
        required String title,
        required String desc,
        required VoidCallback onTap,
      }) {
        return Card(
          elevation: 0,
          color: theme.colorScheme.surfaceVariant.withValues(alpha: 0.18),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          child: ListTile(
            onTap: onTap,
            leading: Icon(icon, color: theme.colorScheme.primary),
            title: Text(title,
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            subtitle: Text(desc, style: const TextStyle(fontSize: 12)),
          ),
        );
      }

      return SafeArea(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  l10n.app_icon_add_title,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 10),
                Text(
                  l10n.app_icon_add_body,
                  style: TextStyle(fontSize: 12.5, height: 1.45, color: Colors.grey),
                ),
                const SizedBox(height: 16),
                option(
                  icon: Icons.shortcut,
                  title: l10n.app_icon_add_shortcut,
                  desc: l10n.app_icon_add_shortcut_desc,
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _addIconToHome(rootContext: rootContext, pinWidget: false);
                  },
                ),
                const SizedBox(height: 8),
                option(
                  icon: Icons.widgets_outlined,
                  title: l10n.app_icon_add_widget,
                  desc: l10n.app_icon_add_widget_desc,
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _addIconToHome(rootContext: rootContext, pinWidget: true);
                  },
                ),
                const SizedBox(height: 8),
                option(
                  icon: Icons.image_outlined,
                  title: l10n.app_icon_add_change_image,
                  desc: l10n.app_icon_add_change_image_desc,
                  onTap: () async {
                    Navigator.pop(sheetContext);
                    final saved = await _pickAndSaveCustomIcon(rootContext, rootContext);
                    if (saved == null) return;
                    await fileManager.setActiveAppIcon('custom');
                    refreshCard(() {});
                    await Future.delayed(const Duration(milliseconds: 150));
                    if (!rootContext.mounted) return;
                    await _showAddToHomeSheet(
                      rootContext: rootContext,
                      fileManager: fileManager,
                      theme: theme,
                      refreshCard: refreshCard,
                    );
                  },
                ),
                const SizedBox(height: 4),
                TextButton(
                  onPressed: () => Navigator.pop(sheetContext),
                  child: Text(L10n.of(sheetContext).ui_cancel),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

/// Call the native pin to pin the custom icon to the desktop, and faithfully feedback the **real**
/// results to the user (no longer say "cancel/launcher not supported" as "added" like the old
/// implementation).
Future<void> _addIconToHome({
  required BuildContext rootContext,
  required bool pinWidget,
}) async {
  final l10n = L10n.of(rootContext);
  final status = pinWidget
      ? await AppManagerService.requestPinIconWidget()
      : await AppManagerService.addHomeScreenShortcut(
          path: PreferencesService.getCustomAppIconPath(),
        );
  debugPrint('Custom icon: add to home (widget=$pinWidget) status=$status');
  if (!rootContext.mounted) return;
  ScaffoldMessenger.of(rootContext).showSnackBar(
    SnackBar(
      content: Text(_iconAddResultMessage(l10n, status)),
      behavior: SnackBarBehavior.floating,
      duration: const Duration(seconds: 3),
    ),
  );
}

/// Native status code → user-readable prompt.
String _iconAddResultMessage(L10n l10n, String status) {
  switch (status) {
    case 'added':
      return l10n.msg_shortcut_added;
    case 'unsupported':
      return l10n.app_icon_add_unsupported;
    case 'cancelled':
      return l10n.app_icon_add_cancelled;
    default:
      return l10n.msg_shortcut_failed;
  }
}

void _showFontFamilyPickerDialog(BuildContext context, FileManagerProvider fileManager, ThemeData theme) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: theme.scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) {
      final current = fileManager.fontFamilyOption;
      final hasCustomFont = fileManager.customFontPath != null;
      final options = [
        {'key': 'system', 'name': L10n.of(context).ui_follow_system_font, 'desc': L10n.of(context).ui_follow_system_font_desc},
        {'key': 'default', 'name': L10n.of(context).msgc2f5e9e4, 'desc': L10n.of(context).msg375c9eb8},
        {'key': 'nothing', 'name': L10n.of(context).msgc540e940, 'desc': L10n.of(context).msg817e321b},
        if (hasCustomFont)
          {'key': 'custom', 'name': L10n.of(context).ui_custom_font_with_name(p.basename(fileManager.customFontPath!)), 'desc': L10n.of(context).msg9db40ad6},
      ];

      return SafeArea(
        child: Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(ctx).viewInsets.bottom,
          ),
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(width: 40, height: 4, decoration: BoxDecoration(color: Colors.grey.withValues(alpha: 0.3), borderRadius: BorderRadius.circular(2))),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    L10n.of(context).msg5228b59f,
                    style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    L10n.of(context).z3nf1135,
                    style: TextStyle(color: theme.colorScheme.onSurface.withValues(alpha: 0.6), fontSize: 13),
                  ),
                  const SizedBox(height: 16),
                  ...options.map((opt) {
                    final isSelected = current == opt['key'];
                    return ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                      title: Text(
                        opt['name']!,
                        style: TextStyle(
                          fontWeight: isSelected ? FontWeight.bold : FontWeight.w600,
                          color: isSelected ? theme.colorScheme.primary : theme.colorScheme.onSurface,
                        ),
                      ),
                      subtitle: Text(
                        opt['desc']!,
                        style: TextStyle(
                          fontSize: 12,
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                        ),
                      ),
                      trailing: isSelected
                          ? Icon(Icons.radio_button_checked_rounded, color: theme.colorScheme.primary)
                          : Icon(Icons.radio_button_off_rounded, color: theme.colorScheme.onSurface.withValues(alpha: 0.3)),
                      onTap: () {
                        fileManager.setFontFamilyOption(opt['key']!);
                        Navigator.pop(ctx);
                      },
                    );
                  }),
                  const SizedBox(height: 16),
                  const Divider(),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    icon: const Icon(Broken.document_upload, size: 20),
                    label: Text(
                      hasCustomFont ? L10n.of(context).msg7372efa5 : L10n.of(context).ui_import_custom_font,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size.fromHeight(46),
                      foregroundColor: theme.colorScheme.primary,
                      side: BorderSide(color: theme.colorScheme.primary.withValues(alpha: 0.5)),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    ),
                    onPressed: () async {
                      Navigator.pop(ctx);
                      final picked = await InternalFilePickerScreen.show(
                        context,
                        rootPath: fileManager.rootPath,
                      );
                      if (picked != null && picked.isNotEmpty) {
                        final filePat = picked.first;
                        final ext = p.extension(filePat).toLowerCase();
                        if (ext == '.ttf' || ext == '.otf') {
                          final success = await fileManager.setCustomFontPath(filePat);
                          if (success) {
                            fileManager.setFontFamilyOption('custom');
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(L10n.of(context).ui_custom_font_applied(p.basename(filePat)))),
                              );
                            }
                          } else {
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(L10n.of(context).msg3186839b)),
                              );
                            }
                          }
                        } else {
                          if (context.mounted) {
                            showDialog(
                              context: context,
                              builder: (context) => AlertDialog(
                                title: Text(L10n.of(context).ui_invalid_file_type),
                                content: Text(L10n.of(context).opentypeotftruetypettf),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(context),
                                    child: Text(L10n.of(context).ui_confirm),
                                  ),
                                ],
                              ),
                            );
                          }
                        }
                      }
                    },
                  ),
                  if (hasCustomFont) ...[
                    const SizedBox(height: 8),
                    TextButton.icon(
                      icon: const Icon(Broken.trash, size: 18, color: Colors.redAccent),
                      label: Text(L10n.of(context).msgcf42dedc, style: TextStyle(color: Colors.redAccent, fontWeight: FontWeight.bold)),
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await fileManager.setCustomFontPath(null);
                        if (current == 'custom') {
                          fileManager.setFontFamilyOption('default');
                        }
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text(L10n.of(context).msg2b9abfaa)),
                          );
                        }
                      },
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}
