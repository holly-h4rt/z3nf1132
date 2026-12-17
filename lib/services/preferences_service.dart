import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../providers/file_manager_provider.dart';
import '../core/category_keys.dart';
import '../models/custom_shortcut_model.dart';
import '../models/category_filter_type.dart';
import '../services/mpv_audio_output_service.dart';

class PreferencesService {
  static const String _keyThemeMode = 'theme_mode';
  static const String _keyAppLocale = 'app_locale';
  static const String _keyShowHiddenFiles = 'show_hidden_files';
  static const String _keyExcludeDotPrefixedFiles = 'exclude_dot_prefixed_files';
  // Clipboard capsule suspension position: {scope: {dx,dy}}, scope = single / pane0 / pane1.
  // The coordinates are the local coordinates of the "center point" relative to the upper left corner of the window area, which can be clamped after the window size changes.
  static const String _keyClipboardFabPositions = 'clipboard_fab_positions';
  static const String _keyAutoOpenCreatedFolder = 'auto_open_created_folder';
  static const String _keyKeepClipboardAfterPaste = 'keep_clipboard_after_paste';
  static const String _keyShowFloatingAddButton = 'show_floating_add_button';
  static const String _keyShowRemoteCloudBadge = 'show_remote_cloud_badge';
  static const String _keyCategoryFilter = 'category_filter';
  static const String _keyRememberCategoryFilter = 'remember_category_filter';
  static const String _keyDefaultToBrowseScreen = 'default_to_browse_screen';
  static const String _keyIsGridView = 'is_grid_view';
  static const String _keyIconScale = 'icon_scale';
  static const String _keyItemPaddingMultiplier = 'item_padding_multiplier';
  static const String _keySortType = 'sort_type';
  static const String _keyCategoryOrder = 'category_order';
  static const String _keyActiveCategories = 'active_categories';
  static const String _keyCategoriesMigratedVersion = 'categories_migrated_version';
  // Current migration version: Incremented every time a new category needs to be completed to the active list.
  // Users of the old version (< current version) will only add a new category to active when starting.
  // Thereafter, it will no longer interfere with the categories that the user actively closed to avoid being re-enabled after restarting.
  static const int kCurrentCategoriesMigratedVersion = 8;
  static const String _keyShowFolderFileCount = 'show_folder_file_count';
  static const String _keyShowBottomActionBar = 'show_bottom_action_bar';
  static const String _keyEnableMultipleTabs = 'enable_multiple_tabs';
  static const String _keyEnableSplitScreen = 'enable_split_screen';
  // Applicable scope of multi-tab pages: singleOnly / splitOnly / all
  static const String _keyMultiTabPaneMode = 'multi_tab_pane_mode';
  static const String _keyShowAddressBar = 'show_address_bar';
  static const String _keyAmoledMode = 'amoled_mode';
  static const String _keyFolderSortTypes = 'folder_sort_types';
  static const String _keyHideActionText = 'hide_action_text';
  static const String _keyMenuIconStyle = 'menu_icon_style';
  static const String _keyRememberLastFolder = 'remember_last_folder';
  static const String _keyDebugLoggingEnabled = 'debug_logging_enabled';
  static const String _keyEditorWordWrap = 'editor_word_wrap';
  static const String _keyEditorShowLineNumbers = 'editor_show_line_numbers';
  static const String _keyEditorReadOnly = 'editor_read_only';

  static SharedPreferences? _prefs;

  static Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    // The old version of Quick Transfer will persist the paired peer device name, but the actual reconnection still needs to be reopened.
    // Scanning "Nearby Devices" occasionally fails to connect. The new version no longer saves/displays device names.
    // Easily clear the remaining data from the old version during startup.
    await _prefs?.remove(_keyQuickTransferKnownPeers);
    await _migrateLegacyCategoryKeys();
    await _applyUiNavBarMigration();
    await _applyFontFamilyOptionMigration();
  }

  /// Rename preferences whose keys or JSON map keys use legacy Chinese category names.
  ///
  /// Category names are part of persisted keys (`cat_count_<name>`,
  /// `media_noise_filter_<name>`, `category_sort_order_<name>`) and JSON map keys
  /// (custom paths, excluded folders, size cache). Migrate them once so existing
  /// settings survive the switch to English identifiers.
  static Future<void> _migrateLegacyCategoryKeys() async {
    final prefs = _prefs;
    if (prefs == null) return;

    const prefixes = <String>[
      'cat_count_',
      'media_noise_filter_',
      'category_sort_order_',
    ];
    for (final key in prefs.getKeys().toList()) {
      for (final prefix in prefixes) {
        if (!key.startsWith(prefix)) continue;
        final oldName = key.substring(prefix.length);
        final newName = migrateCategoryName(oldName);
        if (newName == oldName) continue;
        final newKey = '$prefix$newName';
        if (!prefs.containsKey(newKey)) {
          final value = prefs.get(key);
          if (value is int) {
            await prefs.setInt(newKey, value);
          } else if (value is bool) {
            await prefs.setBool(newKey, value);
          } else if (value is String) {
            await prefs.setString(newKey, value);
          } else if (value is List<String>) {
            await prefs.setStringList(newKey, value);
          }
        }
        await prefs.remove(key);
      }
    }

    for (final key in const <String>[
      _keyCategorySizes,
      _keyCustomCategoryPaths,
      _keyExcludedDefaultPaths,
      _keyExcludedFolders,
      _keyCustomCategoryLabels,
    ]) {
      await _migrateCategoryJsonMap(key);
    }
  }

  static Future<void> _migrateCategoryJsonMap(String key) async {
    final raw = _prefs?.getString(key);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      var changed = false;
      final migrated = <String, dynamic>{};
      decoded.forEach((name, value) {
        final newName = migrateCategoryName(name);
        if (newName != name) changed = true;
        migrated[newName] = value;
      });
      if (changed) {
        await _prefs?.setString(key, jsonEncode(migrated));
      }
    } catch (_) {
      // Leave malformed data untouched; the getters already fall back safely.
    }
  }

  /// UI navigation bar version migration (v2.1.7): The navigation bar position of the old version
  /// defaults to the top (false), and from this time it is forced to default to the bottom (true).
  /// It is only executed once at the first startup after the upgrade, and users can switch freely
  /// thereafter.
  static const String _keyUiNavBarVersion = 'ui_nav_bar_version';
  static Future<void> _applyUiNavBarMigration() async {
    final seen = _prefs?.getInt(_keyUiNavBarVersion) ?? 0;
    if (seen >= 1) return;
    await _prefs?.setBool(_keyShowBottomActionBar, true);
    await _prefs?.setInt(_keyUiNavBarVersion, 1);
  }

  // --- Theme Mode ---
  static ThemeMode getThemeMode() {
    final str = _prefs?.getString(_keyThemeMode) ?? 'system';
    if (str == 'light') return ThemeMode.light;
    if (str == 'dark') return ThemeMode.dark;
    return ThemeMode.system;
  }

  static Future<void> saveThemeMode(ThemeMode mode) async {
    String str = 'system';
    if (mode == ThemeMode.light) str = 'light';
    if (mode == ThemeMode.dark) str = 'dark';
    await _prefs?.setString(_keyThemeMode, str);
  }

  // --- Amoled Mode ---
  static bool getAmoledMode() {
    return _prefs?.getBool(_keyAmoledMode) ?? false;
  }

  static Future<void> saveAmoledMode(bool val) async {
    await _prefs?.setBool(_keyAmoledMode, val);
  }

  // --- File Manager Settings ---
  static bool getDefaultToBrowseScreen() {
    return _prefs?.getBool(_keyDefaultToBrowseScreen) ?? false;
  }

  static Future<void> saveDefaultToBrowseScreen(bool val) async {
    await _prefs?.setBool(_keyDefaultToBrowseScreen, val);
  }

  /// "Remember last opened folder": **Off by default**. If it is not explicitly set, it will return
  /// false (users who have newly installed/have not changed this switch will not restore the last
  /// tab page); after the user manually turns it on, true will be written, and then the user will
  /// choose to go.
  static bool getRememberLastFolder() {
    return _prefs?.getBool(_keyRememberLastFolder) ?? false;
  }

  static Future<void> saveRememberLastFolder(bool val) async {
    await _prefs?.setBool(_keyRememberLastFolder, val);
  }

  /// Diagnostic log master switch: turned off by default (consistent with the release red line).
  /// Only after `WebdavDebugLog.log()` is turned on will the detailed diagnosis be written to
  /// `/storage/emulated/0/Z3nF113/webdav_debug.log`.
  static bool getDebugLoggingEnabled() {
    return _prefs?.getBool(_keyDebugLoggingEnabled) ?? false;
  }

  static Future<void> saveDebugLoggingEnabled(bool val) async {
    await _prefs?.setBool(_keyDebugLoggingEnabled, val);
  }

  static bool getShowHiddenFiles() {
    return _prefs?.getBool(_keyShowHiddenFiles) ?? false;
  }

  static Future<void> saveShowHiddenFiles(bool val) async {
    await _prefs?.setBool(_keyShowHiddenFiles, val);
  }

  /// Independent of the "Show Hidden Files" dot file filtering switch, it is enabled by default.
  /// After turning it on, the browsing page and category page will filter files/directories whose
  /// names start with. (a common source of the recycle bin); after turning it off, it is still
  /// controlled by showHiddenFiles, and users can view hidden items as usual.
  static bool getExcludeDotPrefixedFiles() {
    return _prefs?.getBool(_keyExcludeDotPrefixedFiles) ?? true;
  }

  static Future<void> saveExcludeDotPrefixedFiles(bool val) async {
    await _prefs?.setBool(_keyExcludeDotPrefixedFiles, val);
  }

  /// Read the position of the clipboard floating button of a certain scope (the local coordinates
  /// of the center point relative to the upper left corner of the window area to which it belongs).
  /// Returns null if it has not been hovered.
  static Offset? getClipboardFabPosition(String scope) {
    final raw = _prefs?.getString(_keyClipboardFabPositions);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final value = decoded[scope] as Map<String, dynamic>?;
      if (value == null) return null;
      return Offset(
        (value['dx'] as num).toDouble(),
        (value['dy'] as num).toDouble(),
      );
    } catch (_) {
      return null;
    }
  }

  /// Save the clipboard floating button position of a certain scope; passing null means resetting
  /// to the original position of the top bar.
  static Future<void> saveClipboardFabPosition(String scope, Offset? pos) async {
    final raw = _prefs?.getString(_keyClipboardFabPositions);
    Map<String, dynamic> decoded = {};
    if (raw != null && raw.isNotEmpty) {
      try {
        decoded = jsonDecode(raw) as Map<String, dynamic>;
      } catch (_) {
        decoded = {};
      }
    }
    if (pos == null) {
      decoded.remove(scope);
    } else {
      decoded[scope] = {'dx': pos.dx, 'dy': pos.dy};
    }
    await _prefs?.setString(_keyClipboardFabPositions, jsonEncode(decoded));
  }

  static bool getAutoOpenCreatedFolder() {
    return _prefs?.getBool(_keyAutoOpenCreatedFolder) ?? true;
  }

  static Future<void> saveAutoOpenCreatedFolder(bool val) async {
    await _prefs?.setBool(_keyAutoOpenCreatedFolder, val);
  }

  /// Clipboard "Keep clipboard contents after pasting" is checked (remembered for persistence,
  /// unchecked by default = cleared after pasting).
  static bool getKeepClipboardAfterPaste() {
    return _prefs?.getBool(_keyKeepClipboardAfterPaste) ?? false;
  }

  static Future<void> saveKeepClipboardAfterPaste(bool val) async {
    await _prefs?.setBool(_keyKeepClipboardAfterPaste, val);
  }

  static bool getShowFloatingAddButton() {
    return _prefs?.getBool(_keyShowFloatingAddButton) ?? true;
  }

  static Future<void> saveShowFloatingAddButton(bool val) async {
    await _prefs?.setBool(_keyShowFloatingAddButton, val);
  }

  static bool getShowRemoteCloudBadge() {
    return _prefs?.getBool(_keyShowRemoteCloudBadge) ?? true;
  }

  static Future<void> saveShowRemoteCloudBadge(bool val) async {
    await _prefs?.setBool(_keyShowRemoteCloudBadge, val);
  }

  static Set<CategoryFilterType> getCategoryFilters() {
    final str = _prefs?.getString(_keyCategoryFilter);
    return categoryFilterTypeSetFromString(str);
  }

  static Future<void> saveCategoryFilters(Set<CategoryFilterType> values) async {
    await _prefs?.setString(_keyCategoryFilter, categoryFilterTypesToString(values));
  }

  static bool getRememberCategoryFilter() {
    return _prefs?.getBool(_keyRememberCategoryFilter) ?? false;
  }

  static Future<void> saveRememberCategoryFilter(bool val) async {
    await _prefs?.setBool(_keyRememberCategoryFilter, val);
  }

  /// List and layout styles: Folder/File count header (on by default).
  static bool getShowFolderFileCount() {
    return _prefs?.getBool(_keyShowFolderFileCount) ?? true;
  }

  static Future<void> saveShowFolderFileCount(bool val) async {
    await _prefs?.setBool(_keyShowFolderFileCount, val);
  }

  static bool getShowBottomActionBar() {
    return _prefs?.getBool(_keyShowBottomActionBar) ?? true;
  }

  static Future<void> saveShowBottomActionBar(bool val) async {
    await _prefs?.setBool(_keyShowBottomActionBar, val);
  }

  static const String _keyShowHomeBrowseNav = 'show_home_browse_nav';

  static bool getShowHomeBrowseNav() {
    return _prefs?.getBool(_keyShowHomeBrowseNav) ?? true;
  }

  static Future<void> saveShowHomeBrowseNav(bool val) async {
    await _prefs?.setBool(_keyShowHomeBrowseNav, val);
  }

  /// Whether the "All File Management" permission configuration has been successfully completed.
  /// This flag is persisted in SharedPreferences; clearing the app data will clear it, allowing the
  /// next launch after clearing the data to reboot the user to grant/re-enable the "All File
  /// Management" permission (some ROM systems still report authorization after clearing the data,
  /// but actual access is denied - ghost authorization).
  static bool getPermissionSetupDone() {
    return _prefs?.getBool(_keyPermissionSetupDone) ?? false;
  }

  static Future<void> setPermissionSetupDone(bool val) async {
    await _prefs?.setBool(_keyPermissionSetupDone, val);
  }

  static const String _keyPermissionSetupDone = 'permission_setup_done';

  static const String _keyHomeDirectoryLeft = 'home_directory_left';
  static const String _keyHomeDirectoryRight = 'home_directory_right';

  static String? getHomeDirectoryLeft() {
    return _prefs?.getString(_keyHomeDirectoryLeft);
  }

  static Future<void> saveHomeDirectoryLeft(String? path) async {
    if (path == null) {
      await _prefs?.remove(_keyHomeDirectoryLeft);
    } else {
      await _prefs?.setString(_keyHomeDirectoryLeft, path);
    }
  }

  static String? getHomeDirectoryRight() {
    return _prefs?.getString(_keyHomeDirectoryRight);
  }

  static Future<void> saveHomeDirectoryRight(String? path) async {
    if (path == null) {
      await _prefs?.remove(_keyHomeDirectoryRight);
    } else {
      await _prefs?.setString(_keyHomeDirectoryRight, path);
    }
  }

  static const String _keyShowMediaPreviews = 'show_media_previews';

  static bool getShowMediaPreviews() {
    return _prefs?.getBool(_keyShowMediaPreviews) ?? true;
  }

  static Future<void> saveShowMediaPreviews(bool val) async {
    await _prefs?.setBool(_keyShowMediaPreviews, val);
  }

  static bool getEnableMultipleTabs() {
    return _prefs?.getBool(_keyEnableMultipleTabs) ?? true;
  }

  static Future<void> saveEnableMultipleTabs(bool val) async {
    await _prefs?.setBool(_keyEnableMultipleTabs, val);
  }

  static bool getEnableSplitScreen() {
    return _prefs?.getBool(_keyEnableSplitScreen) ?? false;
  }

  static Future<void> saveEnableSplitScreen(bool val) async {
    await _prefs?.setBool(_keyEnableSplitScreen, val);
  }

  /// The applicable scope of multi-tab page, default is 'all' (multi-tab page is enabled for both
  /// single window and dual window).
  static String getMultiTabPaneMode() {
    return _prefs?.getString(_keyMultiTabPaneMode) ?? 'all';
  }

  static Future<void> saveMultiTabPaneMode(String val) async {
    await _prefs?.setString(_keyMultiTabPaneMode, val);
  }

  static bool getIsGridView() {
    return _prefs?.getBool(_keyIsGridView) ?? false;
  }

  static Future<void> saveIsGridView(bool val) async {
    await _prefs?.setBool(_keyIsGridView, val);
  }

  // Media category pages store list/grid view preferences independently by category
  static const String _keyMediaCategoryGridView = 'media_category_grid_view_';

  // The media classification page stores the "whether to display remote files" preference independently by category (true=display remote, false=local only)
  static const String _keyShowRemoteFilesInCategory = 'show_remote_files_in_category_';

  static bool getShowRemoteFilesInCategory(String mediaType, {bool defaultValue = true}) {
    return _prefs?.getBool('$_keyShowRemoteFilesInCategory$mediaType') ?? defaultValue;
  }

  static Future<void> saveShowRemoteFilesInCategory(String mediaType, bool val) async {
    await _prefs?.setBool('$_keyShowRemoteFilesInCategory$mediaType', val);
  }

  static bool getMediaCategoryGridView(String mediaType, {bool defaultValue = false}) {
    return _prefs?.getBool('$_keyMediaCategoryGridView$mediaType') ?? defaultValue;
  }

  static Future<void> saveMediaCategoryGridView(String mediaType, bool val) async {
    await _prefs?.setBool('$_keyMediaCategoryGridView$mediaType', val);
  }

  // Media classification page sorting method independently by category (persistent, retained after restart)
  static const String _keyCategorySortOrder = 'category_sort_order_';

  static String? getCategorySortOrder(String mediaType) {
    return _prefs?.getString('$_keyCategorySortOrder$mediaType');
  }

  static Future<void> saveCategorySortOrder(String mediaType, String order) async {
    await _prefs?.setString('$_keyCategorySortOrder$mediaType', order);
  }

  // Whether to display the "continue playing" audio/video controller on the media category page
  static const String _keyShowResumeAudio = 'show_resume_audio_controller';
  static const String _keyShowResumeVideo = 'show_resume_video_controller';

  static bool getShowResumeAudio({bool defaultValue = true}) {
    return _prefs?.getBool(_keyShowResumeAudio) ?? defaultValue;
  }

  static Future<void> saveShowResumeAudio(bool val) async {
    await _prefs?.setBool(_keyShowResumeAudio, val);
  }

  static bool getShowResumeVideo({bool defaultValue = true}) {
    return _prefs?.getBool(_keyShowResumeVideo) ?? defaultValue;
  }

  static Future<void> saveShowResumeVideo(bool val) async {
    await _prefs?.setBool(_keyShowResumeVideo, val);
  }

  static double getIconScale() {
    return _prefs?.getDouble(_keyIconScale) ?? 1.0;
  }

  static Future<void> saveIconScale(double val) async {
    await _prefs?.setDouble(_keyIconScale, val);
  }

  static double getItemPaddingMultiplier() {
    return _prefs?.getDouble(_keyItemPaddingMultiplier) ?? 0.0;
  }

  static Future<void> saveItemPaddingMultiplier(double val) async {
    await _prefs?.setDouble(_keyItemPaddingMultiplier, val);
  }

  static FileSortType getSortType() {
    final index = _prefs?.getInt(_keySortType) ?? 0;
    if (index >= 0 && index < FileSortType.values.length) {
      return FileSortType.values[index];
    }
    return FileSortType.nameAsc;
  }

  static Future<void> saveSortType(FileSortType type) async {
    await _prefs?.setInt(_keySortType, type.index);
  }

  static Map<String, FileSortType> getFolderSortTypes() {
    final str = _prefs?.getString(_keyFolderSortTypes);
    if (str == null) return {};
    try {
      final map = jsonDecode(str) as Map<String, dynamic>;
      return map.map((key, value) {
        final idx = value as int;
        if (idx >= 0 && idx < FileSortType.values.length) {
          return MapEntry(key, FileSortType.values[idx]);
        }
        return MapEntry(key, FileSortType.nameAsc);
      });
    } catch (e) {
      debugPrint('Error loading folder sort types: $e');
      return {};
    }
  }

  static Future<void> saveFolderSortTypes(Map<String, FileSortType> map) async {
    final jsonMap = map.map((key, value) => MapEntry(key, value.index));
    await _prefs?.setString(_keyFolderSortTypes, jsonEncode(jsonMap));
  }

  // --- Home Screen Shortcuts ---
  static List<String>? getCategoryOrder() {
    return _prefs?.getStringList(_keyCategoryOrder);
  }

  static Future<void> saveCategoryOrder(List<String> list) async {
    await _prefs?.setStringList(_keyCategoryOrder, list);
  }

  static List<String>? getActiveCategories() {
    return _prefs?.getStringList(_keyActiveCategories);
  }

  static Future<void> saveActiveCategories(List<String> list) async {
    await _prefs?.setStringList(_keyActiveCategories, list);
  }

  static int getCategoriesMigratedVersion() {
    return _prefs?.getInt(_keyCategoriesMigratedVersion) ?? 0;
  }

  static Future<void> saveCategoriesMigratedVersion(int version) async {
    await _prefs?.setInt(_keyCategoriesMigratedVersion, version);
  }

  static int getCategoryCount(String category) {
    return _prefs?.getInt('cat_count_$category') ?? 0;
  }

  static Future<void> saveCategoryCount(String category, int count) async {
    await _prefs?.setInt('cat_count_$category', count);
  }

  static const String _keyCategorySizes = 'cat_sizes';

  /// The total file size of each category saved in batches (bytes, serialized into JSON Map
  /// string).
  static Future<void> saveCategorySizes(Map<String, String> sizes) async {
    final str = jsonEncode(sizes);
    await _prefs?.setString(_keyCategorySizes, str);
  }

  /// Get the total file size cache (bytes) of a single category. If there is no data, null is
  /// returned.
  static int? getCategorySize(String category) {
    final str = _prefs?.getString(_keyCategorySizes);
    if (str == null || str.isEmpty) return null;
    try {
      final map = jsonDecode(str) as Map<String, dynamic>;
      final v = map[category];
      if (v == null) return null;
      return int.tryParse(v.toString());
    } catch (_) {
      return null;
    }
  }

  static const String _keyCustomShortcuts = 'custom_shortcuts';

  static List<CustomShortcutModel>? getCustomShortcuts() {
    final str = _prefs?.getString(_keyCustomShortcuts);
    if (str == null) return null;
    try {
      final list = jsonDecode(str) as List;
      return list.map((e) => CustomShortcutModel.fromJson(e as Map<String, dynamic>)).toList();
    } catch (_) {
      return null;
    }
  }

  static Future<void> saveCustomShortcuts(List<CustomShortcutModel> list) async {
    final str = jsonEncode(list.map((e) => e.toJson()).toList());
    await _prefs?.setString(_keyCustomShortcuts, str);
  }

  static const String _keyPinnedFolderShortcuts = 'pinned_folder_shortcuts';

  static List<CustomShortcutModel> getPinnedFolderShortcuts() {
    final str = _prefs?.getString(_keyPinnedFolderShortcuts);
    if (str == null) return [];
    try {
      final list = jsonDecode(str) as List;
      return list.map((e) => CustomShortcutModel.fromJson(e as Map<String, dynamic>)).toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> savePinnedFolderShortcuts(List<CustomShortcutModel> list) async {
    final str = jsonEncode(list.map((e) => e.toJson()).toList());
    await _prefs?.setString(_keyPinnedFolderShortcuts, str);
  }

  static const String _keyAccentColor = 'accent_color';
  static const String _keyFontFamily = 'font_family';
  /// After "Apply Layout/Font" is upgraded to a single option, the default value will be migrated
  /// to "Follow system font" when launched for the first time. The `font_family=default` saved in
  /// the old version is only the historical default, which does not mean that the user has actively
  /// selected the application font.
  static const String _keyFontFamilyOptionVersion = 'font_family_option_version';
  static const int kFontFamilyOptionVersion = 1;

  static String getAccentColor() {
    return _prefs?.getString(_keyAccentColor) ?? 'blue';
  }

  static Future<void> saveAccentColor(String val) async {
    await _prefs?.setString(_keyAccentColor, val);
  }

  /// One-time migration: The old installation `font_family` has the historical default value
  /// written as 'default'. After upgrading to this version, "Follow system fonts" must be selected
  /// by default, so users cannot mistakenly think that they have selected it. The migration is only
  /// done once; subsequent fonts manually selected by the user will not be overwritten.
  static Future<void> _applyFontFamilyOptionMigration() async {
    final seen = _prefs?.getInt(_keyFontFamilyOptionVersion) ?? 0;
    if (seen >= kFontFamilyOptionVersion) return;
    await _prefs?.setString(_keyFontFamily, 'system');
    // The old independent switch has been discarded and cleared to avoid misreading in subsequent versions.
    await _prefs?.remove(_keyFollowSystemFont);
    await _prefs?.setInt(_keyFontFamilyOptionVersion, kFontFamilyOptionVersion);
  }

  static String getFontFamily() {
    final value = _prefs?.getString(_keyFontFamily) ?? 'system';
    // The bundled Google font choices were removed; map old selections to the default.
    if (value == 'outfit' || value == 'jetbrains' || value == 'montserrat') {
      return 'default';
    }
    return value;
  }

  static Future<void> saveFontFamily(String val) async {
    await _prefs?.setString(_keyFontFamily, val);
    await _prefs?.setInt(_keyFontFamilyOptionVersion, kFontFamilyOptionVersion);
  }

  /// Whether to follow system fonts (enabled by default): When turned on, no in-app fonts will be
  /// applied, and all fonts will follow the system default, which solves the split phenomenon of
  /// "Chinese follows the system and English follows the application"; only use the getFontFamily
  /// selection after turning it off.
  static const String _keyFollowSystemFont = 'follow_system_font';

  static bool getFollowSystemFont() {
    return _prefs?.getBool(_keyFollowSystemFont) ?? true;
  }

  static Future<void> saveFollowSystemFont(bool val) async {
    await _prefs?.setBool(_keyFollowSystemFont, val);
  }

  static Color getSeedColor(String name) {
    switch (name) {
      case 'orange': return const Color(0xFFFF6D00);
      case 'purple': return const Color(0xFF8E24AA);
      case 'green': return const Color(0xFF03FCE3);
      case 'red': return const Color(0xFFD50000);
      case 'gold': return const Color(0xFFFFD600);
      case 'pink': return const Color(0xFFFF2E93);
      case 'sapphire': return const Color(0xFF0F52BA);
      case 'forest': return const Color(0xFFA9FC03);
      case 'peach': return const Color(0xFFFF7F50);
      case 'blue': return const Color(0xFF369FE7);
      case 'custom':
        return getCustomAccentColor();
      default:
        return const Color(0xFF369FE7);
    }
  }

  static const String _keyCustomAccentColor = 'custom_accent_color';

  static Color getCustomAccentColor() {
    final int? value = _prefs?.getInt(_keyCustomAccentColor);
    if (value != null) return Color(value);
    return const Color(0xFF03FCE3); // Default neon green
  }

  static Future<void> saveCustomAccentColor(Color color) async {
    await _prefs?.setInt(_keyCustomAccentColor, color.value);
  }

  static const String _keyFolderIconStyle = 'folder_icon_style';

  static String getFolderIconStyle() {
    return _prefs?.getString(_keyFolderIconStyle) ?? 'solid';
  }

  static Future<void> saveFolderIconStyle(String val) async {
    await _prefs?.setString(_keyFolderIconStyle, val);
  }

  static String getMenuIconStyle() {
    return _prefs?.getString(_keyMenuIconStyle) ?? 'hamburger';
  }

  static Future<void> saveMenuIconStyle(String val) async {
    await _prefs?.setString(_keyMenuIconStyle, val);
  }

  // --- Preferred Media Category default view & Open With preferences ---
  // The media classification page stores "Folder View" preferences independently by category (true=view by folder, false=view by all items)
  static const String _keyPreferFoldersInMedia = 'prefer_folders_in_media_';
  static const String _keyHideNavigationBar = 'hide_navigation_bar';
  static const String _keyDefaultOpenActionPrefix = 'default_open_action_';
  static const String _keySkipOpenWithDialog = 'skip_open_with_dialog';

  static bool getPreferFoldersInMedia(String mediaType, {bool defaultValue = true}) {
    return _prefs?.getBool('$_keyPreferFoldersInMedia$mediaType') ?? defaultValue;
  }

  static Future<void> savePreferFoldersInMedia(String mediaType, bool val) async {
    await _prefs?.setBool('$_keyPreferFoldersInMedia$mediaType', val);
  }

  // --- Media Category Noise Filter Settings ---
  // Enable "Filter small files/short audio and video/0 bytes/damaged" noise filtering by media category. All are enabled by default.
  // Users can close any category individually on the "Customized Shortcuts" page. Key name format `media_noise_filter_<category name>`.
  static const String _keyMediaNoiseFilterPrefix = 'media_noise_filter_';

  /// The default setting for media category noise filtering: All are enabled by default (true).
  /// After closing, this category will no longer be filtered by size/duration and all files will be
  /// retained.
  static bool getMediaNoiseFilter(String category, {bool defaultValue = true}) {
    return _prefs?.getBool('$_keyMediaNoiseFilterPrefix$category') ?? defaultValue;
  }

  static Future<void> saveMediaNoiseFilter(String category, bool enabled) async {
    await _prefs?.setBool('$_keyMediaNoiseFilterPrefix$category', enabled);
  }

  static bool getHideNavigationBar() {
    return _prefs?.getBool(_keyHideNavigationBar) ?? false;
  }

  static Future<void> saveHideNavigationBar(bool val) async {
    await _prefs?.setBool(_keyHideNavigationBar, val);
  }

  static bool getSkipOpenWithDialog() {
    return _prefs?.getBool(_keySkipOpenWithDialog) ?? false;
  }

  static Future<void> saveSkipOpenWithDialog(bool val) async {
    await _prefs?.setBool(_keySkipOpenWithDialog, val);
  }

  // --- Secondary confirmation switch for deleting files ---
  // It is enabled by default (a confirmation dialog is displayed before deletion); after it is closed, it is deleted directly without prompting.
  // This value will be persisted if "Delete without prompting" is checked in the dialog or the switch is turned off on the settings page.
  static const String _keyDeleteConfirmEnabled = 'delete_confirm_enabled';

  static bool getDeleteConfirmEnabled() {
    return _prefs?.getBool(_keyDeleteConfirmEnabled) ?? true;
  }

  static Future<void> saveDeleteConfirmEnabled(bool val) async {
    await _prefs?.setBool(_keyDeleteConfirmEnabled, val);
  }

  static String? getDefaultOpenAction(String ext) {
    final sanitizedExt = ext.toLowerCase().replaceAll('.', '');
    return _prefs?.getString('$_keyDefaultOpenActionPrefix$sanitizedExt');
  }

  static Future<void> saveDefaultOpenAction(String ext, String action) async {
    final sanitizedExt = ext.toLowerCase().replaceAll('.', '');
    await _prefs?.setString('$_keyDefaultOpenActionPrefix$sanitizedExt', action);
  }

  static bool getPdfResetDone() {
    return _prefs?.getBool('pdf_reset_done_v1') ?? false;
  }

  static Future<void> savePdfResetDone() async {
    await _prefs?.setBool('pdf_reset_done_v1', true);
  }

  static Future<void> clearAllDefaultOpenActions() async {
    final keys = _prefs?.getKeys() ?? {};
    final keysToRemove = keys.where((k) => k.startsWith(_keyDefaultOpenActionPrefix)).toList();
    for (final key in keysToRemove) {
      await _prefs?.remove(key);
    }
  }

  // --- Address Bar Settings ---
  static bool getShowAddressBar() {
    return _prefs?.getBool(_keyShowAddressBar) ?? true;
  }

  static Future<void> saveShowAddressBar(bool val) async {
    await _prefs?.setBool(_keyShowAddressBar, val);
  }

  // --- Dual Finger Swipe Settings ---
  static const String _keyEnableDualFingerSwipe = 'enable_dual_finger_swipe';

  static bool getEnableDualFingerSwipe() {
    return _prefs?.getBool(_keyEnableDualFingerSwipe) ?? false;
  }

  static Future<void> saveEnableDualFingerSwipe(bool val) async {
    await _prefs?.setBool(_keyEnableDualFingerSwipe, val);
  }

  // --- Swipe Mode Settings ---
  static const String _keySwipeMode = 'swipe_mode'; // 'single' or 'dual'

  static String getSwipeMode() {
    return _prefs?.getString(_keySwipeMode) ?? 'single';
  }

  static Future<void> saveSwipeMode(String val) async {
    await _prefs?.setString(_keySwipeMode, val);
  }

  static const String _keyShowRecentFiles = 'show_recent_files';
  static const String _keyEnableFolderHighlight = 'enable_folder_highlight';

  static bool getShowRecentFiles() {
    return _prefs?.getBool(_keyShowRecentFiles) ?? true;
  }

  static Future<void> saveShowRecentFiles(bool val) async {
    await _prefs?.setBool(_keyShowRecentFiles, val);
  }

  static bool getEnableFolderHighlight() {
    return _prefs?.getBool(_keyEnableFolderHighlight) ?? true;
  }

  static Future<void> saveEnableFolderHighlight(bool val) async {
    await _prefs?.setBool(_keyEnableFolderHighlight, val);
  }

  static const String _keyEnableDragDrop = 'enable_drag_drop';
  static const String _keyShowDragDropDialog = 'show_drag_drop_dialog';

  static bool getEnableDragDrop() {
    return _prefs?.getBool(_keyEnableDragDrop) ?? false;
  }

  static Future<void> saveEnableDragDrop(bool val) async {
    await _prefs?.setBool(_keyEnableDragDrop, val);
  }

  static bool getShowDragDropDialog() {
    return _prefs?.getBool(_keyShowDragDropDialog) ?? true;
  }

  static Future<void> saveShowDragDropDialog(bool val) async {
    await _prefs?.setBool(_keyShowDragDropDialog, val);
  }

  static const String _keyUse24HourFormat = 'use_24_hour_format';
  static const String _keyDateFormat = 'date_format';
  static const String _keyHideTimeAndDate = 'hide_time_and_date';
  static const String _keyShowFolderContentsCount = 'show_folder_contents_count';

  static bool getUse24HourFormat() {
    return _prefs?.getBool(_keyUse24HourFormat) ?? true;
  }

  static Future<void> saveUse24HourFormat(bool val) async {
    await _prefs?.setBool(_keyUse24HourFormat, val);
  }

  /// User-selected date format (intl DateFormat mode, default yyyy-MM-dd).
  static String getDateFormat() {
    return _prefs?.getString(_keyDateFormat) ?? 'yyyy-MM-dd';
  }

  static Future<void> saveDateFormat(String val) async {
    await _prefs?.setString(_keyDateFormat, val);
  }

  static bool getHideTimeAndDate() {
    return _prefs?.getBool(_keyHideTimeAndDate) ?? false;
  }

  static Future<void> saveHideTimeAndDate(bool val) async {
    await _prefs?.setBool(_keyHideTimeAndDate, val);
  }

  static bool getShowFolderContentsCount() {
    return _prefs?.getBool(_keyShowFolderContentsCount) ?? false;
  }

  static Future<void> saveShowFolderContentsCount(bool val) async {
    await _prefs?.setBool(_keyShowFolderContentsCount, val);
  }

  static const String _keyShowFolderSizes = 'show_folder_sizes';

  static bool getShowFolderSizes() {
    return _prefs?.getBool(_keyShowFolderSizes) ?? false;
  }

  static Future<void> saveShowFolderSizes(bool val) async {
    await _prefs?.setBool(_keyShowFolderSizes, val);
  }

  // --- Bottom action bar position (#2) ---
  static const String _keyBottomBarPosition = 'bottom_bar_position'; // 'spread' | 'left' | 'center' | 'right' | 'full'

  static String getBottomBarPosition() {
    return _prefs?.getString(_keyBottomBarPosition) ?? 'spread';
  }

  static Future<void> saveBottomBarPosition(String val) async {
    await _prefs?.setString(_keyBottomBarPosition, val);
  }

  // --- Home page category icon display label (#8) ---
  static const String _keyShowCategoryLabels = 'show_category_labels';

  static bool getShowCategoryLabels() {
    return _prefs?.getBool(_keyShowCategoryLabels) ?? true;
  }

  static Future<void> saveShowCategoryLabels(bool val) async {
    await _prefs?.setBool(_keyShowCategoryLabels, val);
  }

  // --- Picture Editor DPI Mode (#1) ---
  static const String _keyImageEditorDpiMode = 'image_editor_dpi_mode'; // 'pixel' | 'physical'
  static const String _keyImageEditorTargetDpi = 'image_editor_target_dpi';
  static const String _keyImageEditorFileSizeLimit = 'image_editor_file_size_limit'; // KB, 0=no limit

  static String getImageEditorDpiMode() {
    return _prefs?.getString(_keyImageEditorDpiMode) ?? 'pixel';
  }

  static Future<void> saveImageEditorDpiMode(String val) async {
    await _prefs?.setString(_keyImageEditorDpiMode, val);
  }

  static int getImageEditorTargetDpi() {
    return _prefs?.getInt(_keyImageEditorTargetDpi) ?? 200;
  }

  static Future<void> saveImageEditorTargetDpi(int val) async {
    await _prefs?.setInt(_keyImageEditorTargetDpi, val);
  }

  static int getImageEditorFileSizeLimit() {
    return _prefs?.getInt(_keyImageEditorFileSizeLimit) ?? 0;
  }

  static Future<void> saveImageEditorFileSizeLimit(int val) async {
    await _prefs?.setInt(_keyImageEditorFileSizeLimit, val);
  }

  // --- Video hard decoding mode (#11) ---
  static const String _keyVideoHwDec = 'video_hw_dec'; // 'auto' | 'auto-safe' | 'no'

  static String getVideoHwDec() {
    return _prefs?.getString(_keyVideoHwDec) ?? 'auto-safe';
  }

  static Future<void> saveVideoHwDec(String val) async {
    await _prefs?.setString(_keyVideoHwDec, val);
  }

  // ---Audio Equalizer Presets (#12) ---
  static const String _keyAudioEqPreset = 'audio_eq_preset'; // 'flat' | 'vocal' | 'bass' | 'live' | 'jazz'

  static String getAudioEqPreset() {
    return _prefs?.getString(_keyAudioEqPreset) ?? 'flat';
  }

  static Future<void> saveAudioEqPreset(String val) async {
    await _prefs?.setString(_keyAudioEqPreset, val);
  }

  // --- AMOLED Pure black theme extension: apply to all pages (#9) ---
  static const String _keyAmoledPureBlackAllPages = 'amoled_pure_black_all_pages';

  static bool getAmoledPureBlackAllPages() {
    return _prefs?.getBool(_keyAmoledPureBlackAllPages) ?? true;
  }

  static Future<void> saveAmoledPureBlackAllPages(bool val) async {
    await _prefs?.setBool(_keyAmoledPureBlackAllPages, val);
  }

  // --- VirusTotal API Key (#5a) ---
  static const String _keyVirusTotalApiKey = 'virustotal_api_key';

  static String? getVirusTotalApiKey() {
    return _prefs?.getString(_keyVirusTotalApiKey);
  }

  static Future<void> saveVirusTotalApiKey(String key) async {
    await _prefs?.setString(_keyVirusTotalApiKey, key);
  }

  // --- VirusTotal scan switch (independent of API Key, turning it off does not clear the Key) ---
  static const String _keyVirusTotalScanEnabled = 'virustotal_scan_enabled';

  static bool getVirusTotalScanEnabled() {
    return _prefs?.getBool(_keyVirusTotalScanEnabled) ?? false;
  }

  static Future<void> saveVirusTotalScanEnabled(bool val) async {
    await _prefs?.setBool(_keyVirusTotalScanEnabled, val);
  }

  // --- APK Silent installation (root/shizuku) ---
  static const String _keySilentInstall = 'silent_install_enabled';

  static bool getSilentInstall() {
    // Enabled by default: Automatically install silently when root/shizuku permission is detected
    return _prefs?.getBool(_keySilentInstall) ?? true;
  }

  static Future<void> saveSilentInstall(bool val) async {
    await _prefs?.setBool(_keySilentInstall, val);
  }

  // --- Keep the installation package after installation (prevent the system installer from automatically deleting the source APK) ---
  static const String _keyKeepApkAfterInstall = 'keep_apk_after_install';

  static bool getKeepApkAfterInstall() {
    return _prefs?.getBool(_keyKeepApkAfterInstall) ?? false;
  }

  static Future<void> saveKeepApkAfterInstall(bool val) async {
    await _prefs?.setBool(_keyKeepApkAfterInstall, val);
  }

  // --- APK Open with: 'builtin' (built-in installer) / 'chooser' (system selector, allowing third-party installers to take over) ---
  static const String _keyApkOpenMode = 'apk_open_mode';

  static String getApkOpenMode() {
    // The default built-in installer (maintains historical behavior), users can switch to the system selector in "APK Installation Settings"
    return _prefs?.getString(_keyApkOpenMode) ?? 'builtin';
  }

  static Future<void> saveApkOpenMode(String mode) async {
    await _prefs?.setString(_keyApkOpenMode, mode);
  }

  // ---Transfer mode: false = concurrent upload of multiple files (default, peak speed priority);
  // true = Single file upload in sequence (stability first: each file is immediately downloaded to the server after being uploaded,
  // Completed files are not lost when the network is interrupted, suitable for mobile network / VPN / SOCKS5 tunnel) ---
  static const String _keyTransferSequentialMode = 'transfer_sequential_mode';

  static bool getTransferSequentialMode() {
    return _prefs?.getBool(_keyTransferSequentialMode) ?? false;
  }

  static Future<void> saveTransferSequentialMode(bool val) async {
    await _prefs?.setBool(_keyTransferSequentialMode, val);
  }

  // --- Fingerprint unlocking master switch (off by default; decoupled from whether credentials are registered to ensure that it is off by default for new users) ---
  static const String _keyBiometricUnlockEnabled = 'biometric_unlock_enabled';

  static bool getBiometricUnlockEnabled() {
    return _prefs?.getBool(_keyBiometricUnlockEnabled) ?? false;
  }

  static Future<void> saveBiometricUnlockEnabled(bool val) async {
    await _prefs?.setBool(_keyBiometricUnlockEnabled, val);
  }

  // --- Background playback battery optimization whitelist prompt (#13) ---
  static const String _keyBatteryOptDismissed = 'battery_opt_dismissed';

  static bool getBatteryOptDismissed() {
    return _prefs?.getBool(_keyBatteryOptDismissed) ?? false;
  }

  static Future<void> saveBatteryOptDismissed(bool val) async {
    await _prefs?.setBool(_keyBatteryOptDismissed, val);
  }

  static const String _keyCachedTotalStorage = 'cached_total_storage';
  static const String _keyCachedUsedStorage = 'cached_used_storage';

  static int getCachedTotalStorage() {
    return _prefs?.getInt(_keyCachedTotalStorage) ?? 0;
  }

  static Future<void> saveCachedTotalStorage(int val) async {
    await _prefs?.setInt(_keyCachedTotalStorage, val);
  }

  static int getCachedUsedStorage() {
    return _prefs?.getInt(_keyCachedUsedStorage) ?? 0;
  }

  static Future<void> saveCachedUsedStorage(int val) async {
    await _prefs?.setInt(_keyCachedUsedStorage, val);
  }

  // --- Storage analysis (space) scan result cache ---
  //
  // Directory recursive statistics must traverse the entire internal storage at one time, and will inevitably be run again after a cold start ⇒ User perception
  // "Close the app and start the calculation again." Here, the last category volume is persisted, and the rendering cache is opened immediately after entering the page.
  // Silently rescan and overwrite in the background. `updatedAt` is used to determine whether the cache is new enough.
  static const String _keySpaceScanCache = 'space_scan_cache_v1';

  /// Read cache. Return null if no cache is available (first time installation/corrupted).
  static Map<String, dynamic>? getSpaceScanCache() {
    final str = _prefs?.getString(_keySpaceScanCache);
    if (str == null || str.isEmpty) return null;
    try {
      final decoded = jsonDecode(str);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  static Future<void> saveSpaceScanCache(Map<String, dynamic> data) async {
    try {
      await _prefs?.setString(_keySpaceScanCache, jsonEncode(data));
    } catch (_) {}
  }

  // --- Installed application list cache ---
  //
  // Native getInstalledApps will do queryStatsForPackage / getPackageInfo for each package
  // (Packet-by-packet IPC + disk io), it is a second-level overhead for hundreds of packets. The page that is behind the cache list will be opened in seconds.
  // Refresh in the background. The icon is not cached (it is large and changes with the theme), it is taken care of by the memory `_iconCache`.
  static const String _keyInstalledAppsCache = 'installed_apps_cache_v1';

  static List<Map<String, dynamic>> getInstalledAppsCache() {
    final str = _prefs?.getString(_keyInstalledAppsCache);
    if (str == null || str.isEmpty) return [];
    try {
      final decoded = jsonDecode(str) as List<dynamic>;
      return decoded.map((e) => Map<String, dynamic>.from(e)).toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> saveInstalledAppsCache(
    List<Map<String, dynamic>> list,
  ) async {
    try {
      await _prefs?.setString(_keyInstalledAppsCache, jsonEncode(list));
    } catch (_) {}
  }

  static const String _keyAdaptiveMultiLineNames = 'adaptive_multiline_names';

  static bool getAdaptiveMultiLineNames() {
    return _prefs?.getBool(_keyAdaptiveMultiLineNames) ?? true;
  }

  static Future<void> saveAdaptiveMultiLineNames(bool val) async {
    await _prefs?.setBool(_keyAdaptiveMultiLineNames, val);
  }

  // Display three-dot action buttons (opposite to hide_action_menu_buttons semantics, enabled by default)
  static const String _keyShowActionMenuButtons = 'show_action_menu_buttons';

  static bool getShowActionMenuButtons() {
    return _prefs?.getBool(_keyShowActionMenuButtons) ?? true;
  }

  static Future<void> saveShowActionMenuButtons(bool val) async {
    await _prefs?.setBool(_keyShowActionMenuButtons, val);
  }

  // Three-dot button display mode: 'all' | 'single' | 'dual'
  static const String _keyActionMenuDisplayMode = 'action_menu_display_mode';

  static String getActionMenuDisplayMode() {
    return _prefs?.getString(_keyActionMenuDisplayMode) ?? 'all';
  }

  static Future<void> saveActionMenuDisplayMode(String val) async {
    await _prefs?.setString(_keyActionMenuDisplayMode, val);
  }

  static const String _keyAudioBackgroundPlay = 'audio_background_play';
  static const String _keyActiveAppIcon = 'active_app_icon';
  static const String _keyDesktopLyricEnabled = 'desktop_lyric_enabled';
  static const String _keyOpenSLESOutput = 'opensles_output';
  /// mpv AO compatibility mode ([MpvAoMode.key]). The old key [_keyOpenSLESOutput] is a migration
  /// source only.
  static const String _keyAudioOutputMode = 'audio_output_mode';

  static bool getAudioBackgroundPlay() {
    return _prefs?.getBool(_keyAudioBackgroundPlay) ?? false;
  }

  static Future<void> saveAudioBackgroundPlay(bool val) async {
    await _prefs?.setBool(_keyAudioBackgroundPlay, val);
  }

  /// mpv audio output (AO) compatibility mode, default [MpvAoMode.auto] (audiotrack takes priority
  /// and can be taken over by sound effects applications). See [MpvAoMode] for gear semantics.
  ///
  /// ⚠️ The old implementation is a Boolean switch `opensles_output`, and its comment "AudioTrack
  /// is used by default, and OpenSL ES is turned on when enabled" is **wrong**: media_kit has
  /// written `ao` as a single value `opensles` by default on real Android devices, so the actual AO
  /// is exactly the same when the switch is turned on/off. The old keys are retained here for
  /// migration: If old users have turned on the switch, they will be migrated to
  /// [MpvAoMode.openSlEs] (maintaining their original behavior).
  static MpvAoMode getAudioOutputMode() {
    final stored = _prefs?.getString(_keyAudioOutputMode);
    if (stored != null) return MpvAoMode.fromKey(stored);
    final legacy = _prefs?.getBool(_keyOpenSLESOutput) ?? false;
    return legacy ? MpvAoMode.openSlEs : MpvAoMode.auto;
  }

  static Future<void> saveAudioOutputMode(MpvAoMode mode) async {
    await _prefs?.setString(_keyAudioOutputMode, mode.key);
    // Synchronous maintenance of old keys: so that the behavior will not completely jump when going back to the old version (the old version only recognizes this Boolean value,
    // And it was "Should audiotrack be added to the candidates?"). Gear semantics in downgrade scenarios
    // There is no one-to-one correspondence. Here we only ensure that the Boolean value is on the "reasonable" side: non-auto is considered on.
    await _prefs?.setBool(_keyOpenSLESOutput, mode != MpvAoMode.auto);
  }

  static bool getDesktopLyricEnabled() {
    return _prefs?.getBool(_keyDesktopLyricEnabled) ?? false;
  }

  static Future<void> saveDesktopLyricEnabled(bool val) async {
    await _prefs?.setBool(_keyDesktopLyricEnabled, val);
  }

  // --- Automatically download lyrics ---
  /// Automatically search online when lyrics cannot be found locally (default **on**: what the user
  /// wants is "open and there will be lyrics"). Only the "Auto" path is controlled; the manual
  /// "Online search for lyrics" is not affected by this switch.
  static const String _keyAutoDownloadLyrics = 'auto_download_lyrics';

  static bool getAutoDownloadLyrics() {
    return _prefs?.getBool(_keyAutoDownloadLyrics) ?? true;
  }

  static Future<void> saveAutoDownloadLyrics(bool val) async {
    await _prefs?.setBool(_keyAutoDownloadLyrics, val);
  }

  // --- Audio Playback Mode (0=sequential, 1=list loop, 2=single loop, 3=shuffle) ---
  static const String _keyAudioPlaybackMode = 'audio_playback_mode';

  static int getAudioPlaybackMode() {
    return _prefs?.getInt(_keyAudioPlaybackMode) ?? 0;
  }

  static Future<void> saveAudioPlaybackMode(int mode) async {
    await _prefs?.setInt(_keyAudioPlaybackMode, mode.clamp(0, 3));
  }

  static String getActiveAppIcon() {
    return _prefs?.getString(_keyActiveAppIcon) ?? 'default';
  }

  static Future<void> saveActiveAppIcon(String val) async {
    await _prefs?.setString(_keyActiveAppIcon, val);
  }

  static bool getHideActionText() {
    return _prefs?.getBool(_keyHideActionText) ?? false;
  }

  static Future<void> saveHideActionText(bool val) async {
    await _prefs?.setBool(_keyHideActionText, val);
  }

  static const String _keyCustomCategoryPaths = 'custom_category_paths';

  // --- Remote Server Cache Settings ---
  static const String _keyRemoteCacheAutoCleanDays = 'remote_cache_auto_clean_days';
  static const String _keyRemoteCacheAutoCleanMinutes = 'remote_cache_auto_clean_minutes';
  static const String _keyRemoteCacheLastCleanTime = 'remote_cache_last_clean_time';
  static const String _keyRemoteMediaThumbnailPreview = 'remote_media_thumbnail_preview';
  static const String _keyWebSharePort = 'web_share_port';
  static const String _keyFtpPort = 'ftp_port';

  /// Crash forensics: The user has been prompted for the report file name (to avoid repeated
  /// prompts for the same report).
  static const String _keyNotifiedCrashReports = 'crash_notified_reports';

  /// Crash forensics: **Report file name once delivered to the public archive directory**
  /// ("Delivered Ledger").
  ///
  /// and `_keyNotifiedCrashReports` are two different things, do not merge them: the prompt
  /// collection is only written after the prompt actually pops up, and only contains `exit_*` /
  /// `java_crash_*`; the ledger overwrites **all** files that will be copied by the native image to
  /// determine whether "the missing copy in the public directory was deleted by the user" - if so,
  /// it will not be added back.
  static const String _keyDeliveredCrashReports = 'crash_delivered_reports';


  /// Gets the automatic cleanup interval in minutes. Default is 0 (no automatic cleaning). 0 means
  /// no automatic cleaning.
  static int getRemoteCacheAutoCleanMinutes() {
    // Compatible with older versions: if the new key does not exist but the old key has a value, convert to the new unit
    if (_prefs?.containsKey(_keyRemoteCacheAutoCleanMinutes) ?? false) {
      return _prefs?.getInt(_keyRemoteCacheAutoCleanMinutes) ?? 0;
    }
    // Old version value converted to minutes
    final oldDays = _prefs?.getInt(_keyRemoteCacheAutoCleanDays) ?? 0;
    if (oldDays > 0) {
      return oldDays * 24 * 60;
    }
    // The first installation does not automatically clean up by default.
    return 0;
  }

  static Future<void> saveRemoteCacheAutoCleanMinutes(int minutes) async {
    await _prefs?.setInt(_keyRemoteCacheAutoCleanMinutes, minutes);
  }

  static int getRemoteCacheLastCleanTime() {
    return _prefs?.getInt(_keyRemoteCacheLastCleanTime) ?? 0;
  }

  static Future<void> saveRemoteCacheLastCleanTime(int timestamp) async {
    await _prefs?.setInt(_keyRemoteCacheLastCleanTime, timestamp);
  }

  /// A collection of "prompted" report names for crash forensics.
  ///
  /// The criterion must be **report name** instead of "number of new copies this time": once the
  /// report file is deleted (cache cleaning/user manual deletion/reinstallation), the same report
  /// will be prompted again based on the number of copies, resulting in infinite repetition of
  /// prompts (2026-09-25 user actual test). The name contains the crash timestamp, which is
  /// naturally unique.
  static List<String> getNotifiedCrashReports() {
    return _prefs?.getStringList(_keyNotifiedCrashReports) ?? const <String>[];
  }

  static Future<void> saveNotifiedCrashReports(List<String> names) async {
    await _prefs?.setStringList(_keyNotifiedCrashReports, names);
  }

  /// Crash forensics "delivered ledger": the report name that once appeared in the public archive
  /// directory.
  ///
  /// There is only one purpose: **Do not add back reports deleted by users**. Natively, every time
  /// it is started, the public directory in the private archive will be filled in (to keep each
  /// other in check), so after the user manually deletes the old report, it will be resurrected as
  /// it is, looking like "a bunch of crashes again" (2026-09-28 user test). The ledger minus the
  /// current status of the public directory = those deleted by the user.
  static List<String> getDeliveredCrashReports() {
    return _prefs?.getStringList(_keyDeliveredCrashReports) ?? const <String>[];
  }

  static Future<void> saveDeliveredCrashReports(List<String> names) async {
    await _prefs?.setStringList(_keyDeliveredCrashReports, names);
  }

  /// Get remote media file thumbnail preview switch
  static bool getRemoteMediaThumbnailPreview() {
    return _prefs?.getBool(_keyRemoteMediaThumbnailPreview) ?? false;
  }

  static Future<void> saveRemoteMediaThumbnailPreview(bool val) async {
    await _prefs?.setBool(_keyRemoteMediaThumbnailPreview, val);
  }

  /// Get the Web sharing port, default 8080
  static int getWebSharePort() {
    return _prefs?.getInt(_keyWebSharePort) ?? 8080;
  }

  static Future<void> saveWebSharePort(int port) async {
    await _prefs?.setInt(_keyWebSharePort, port);
  }

  /// Get FTP shared port, default 9999
  static int getFtpPort() {
    return _prefs?.getInt(_keyFtpPort) ?? 9999;
  }

  static Future<void> saveFtpPort(int port) async {
    await _prefs?.setInt(_keyFtpPort, port);
  }

  static const String _keyFtpUsername = 'ftp_username';
  static const String _keyFtpPassword = 'ftp_password';
  static const String _keyFtpAnonymous = 'ftp_anonymous';

  static String getFtpUsername() {
    return _prefs?.getString(_keyFtpUsername) ?? 'Anonymous';
  }

  static Future<void> saveFtpUsername(String username) async {
    await _prefs?.setString(_keyFtpUsername, username);
  }

  static String getFtpPassword() {
    return _prefs?.getString(_keyFtpPassword) ?? '';
  }

  static Future<void> saveFtpPassword(String password) async {
    await _prefs?.setString(_keyFtpPassword, password);
  }

  /// FTP Whether to use anonymous mode, default true
  static bool getFtpAnonymous() {
    return _prefs?.getBool(_keyFtpAnonymous) ?? true;
  }

  static Future<void> saveFtpAnonymous(bool anonymous) async {
    await _prefs?.setBool(_keyFtpAnonymous, anonymous);
  }

  static const String _keyWebSharePassword = 'web_share_password';

  /// Web sharing access password; if empty, authentication is not enabled (only in local network
  /// trust scenarios)
  static String getWebSharePassword() {
    return _prefs?.getString(_keyWebSharePassword) ?? '';
  }

  static Future<void> saveWebSharePassword(String password) async {
    await _prefs?.setString(_keyWebSharePassword, password);
  }

  static Map<String, List<String>> getCustomCategoryPaths() {
    final str = _prefs?.getString(_keyCustomCategoryPaths);
    if (str == null) return {};
    try {
      final map = jsonDecode(str) as Map<String, dynamic>;
      return map.map((key, value) => MapEntry(key, List<String>.from(value)));
    } catch (_) {
      return {};
    }
  }

  static Future<void> saveCustomCategoryPaths(Map<String, List<String>> map) async {
    await _prefs?.setString(_keyCustomCategoryPaths, jsonEncode(map));
  }

  static const String _keyExcludedDefaultPaths = 'excluded_default_paths';

  static Map<String, List<String>> getExcludedDefaultPaths() {
    final str = _prefs?.getString(_keyExcludedDefaultPaths);
    if (str == null) return {};
    try {
      final map = jsonDecode(str) as Map<String, dynamic>;
      return map.map((key, value) => MapEntry(key, List<String>.from(value)));
    } catch (_) {
      return {};
    }
  }

  static Future<void> saveExcludedDefaultPaths(Map<String, List<String>> map) async {
    await _prefs?.setString(_keyExcludedDefaultPaths, jsonEncode(map));
  }

  // ---Category shielding folder (after adding, this category will no longer scan/index files under this folder) ---
  static const String _keyExcludedFolders = 'excluded_folders';

  static Map<String, List<String>> getExcludedFolders() {
    final str = _prefs?.getString(_keyExcludedFolders);
    if (str == null) return {};
    try {
      final map = jsonDecode(str) as Map<String, dynamic>;
      return map.map((key, value) => MapEntry(key, List<String>.from(value)));
    } catch (_) {
      return {};
    }
  }

  static Future<void> saveExcludedFolders(Map<String, List<String>> map) async {
    await _prefs?.setString(_keyExcludedFolders, jsonEncode(map));
  }

  static const String _keyCustomCategoryLabels = 'custom_category_labels';

  static Map<String, String> getCustomCategoryLabels() {
    final str = _prefs?.getString(_keyCustomCategoryLabels);
    if (str == null) return {};
    try {
      return Map<String, String>.from(jsonDecode(str) as Map<String, dynamic>);
    } catch (_) {
      return {};
    }
  }

  static Future<void> saveCustomCategoryLabels(Map<String, String> map) async {
    await _prefs?.setString(_keyCustomCategoryLabels, jsonEncode(map));
  }

  static const String _keyCustomFontPath = 'custom_font_path';

  static String? getCustomFontPath() {
    return _prefs?.getString(_keyCustomFontPath);
  }

  static Future<void> saveCustomFontPath(String? val) async {
    if (val == null) {
      await _prefs?.remove(_keyCustomFontPath);
    } else {
      await _prefs?.setString(_keyCustomFontPath, val);
    }
  }

  static const String _keyCustomAppIconPath = 'custom_app_icon_path';

  static String? getCustomAppIconPath() {
    return _prefs?.getString(_keyCustomAppIconPath);
  }

  static Future<void> saveCustomAppIconPath(String? val) async {
    if (val == null) {
      await _prefs?.remove(_keyCustomAppIconPath);
    } else {
      await _prefs?.setString(_keyCustomAppIconPath, val);
    }
  }

  static const String _keyDisableLeftBackGesture = 'disable_left_back_gesture';

  static bool getDisableLeftBackGesture() {
    return _prefs?.getBool(_keyDisableLeftBackGesture) ?? false;
  }

  static Future<void> saveDisableLeftBackGesture(bool val) async {
    await _prefs?.setBool(_keyDisableLeftBackGesture, val);
  }

  static const String _keyTabsList = 'tabs_list';

  static List<Map<String, dynamic>> getSavedTabs() {
    final str = _prefs?.getString(_keyTabsList);
    if (str == null) return [];
    try {
      final decoded = jsonDecode(str) as List<dynamic>;
      return decoded.map((e) => Map<String, dynamic>.from(e)).toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> saveSavedTabs(List<Map<String, dynamic>> list) async {
    await _prefs?.setString(_keyTabsList, jsonEncode(list));
  }

  // --- Hide Navigation Labels ---
  static const String _keyHideNavLabels = 'hide_nav_labels';

  static bool getHideNavLabels() {
    return _prefs?.getBool(_keyHideNavLabels) ?? false;
  }

  static Future<void> saveHideNavLabels(bool val) async {
    await _prefs?.setBool(_keyHideNavLabels, val);
  }

  // --- Trailing Info Type ---
  static const String _keyTrailingInfoType = 'trailing_info_type';

  static String getTrailingInfoType() {
    return _prefs?.getString(_keyTrailingInfoType) ?? 'none';
  }

  static Future<void> saveTrailingInfoType(String val) async {
    await _prefs?.setString(_keyTrailingInfoType, val);
  }

  // --- Category Icon Shape ---
  static const String _keyCategoryIconShape = 'category_icon_shape';

  static String getCategoryIconShape() {
    return _prefs?.getString(_keyCategoryIconShape) ?? 'square';
  }

  static Future<void> saveCategoryIconShape(String val) async {
    await _prefs?.setString(_keyCategoryIconShape, val);
  }

  static String getAppLocale() {
    return _prefs?.getString(_keyAppLocale) ?? 'system';
  }

  static Future<void> saveAppLocale(String val) async {
    await _prefs?.setString(_keyAppLocale, val);
  }

  // --- Fast transmission receiving path ---
  static const String _keyQuickTransferReceivePath = 'quick_transfer_receive_path';

  /// The default saving path of the quick transfer receiving page is
  /// /storage/emulated/0/Z3nF113/Receive by default.
  static String getQuickTransferReceivePath() {
    return _prefs?.getString(_keyQuickTransferReceivePath) ?? '/storage/emulated/0/Z3nF113/Receive';
  }

  static Future<void> saveQuickTransferReceivePath(String val) async {
    await _prefs?.setString(_keyQuickTransferReceivePath, val);
  }

  // --- Fast transfer has remembered the device (historical key, disabled) ---
  // This key is only reserved for cleaning up residual data from old versions at startup; newer versions no longer read/write device names.
  static const String _keyQuickTransferKnownPeers = 'quick_transfer_known_peers';

  static const String _keyHasSelectedLanguage = 'has_selected_language';

  /// Agreed version of the Privacy Policy (0 = never agreed).
  ///
  /// When there is a substantial change in the policy, add [kPrivacyPolicyVersion] (see
  /// `privacy_policy_dialog.dart`) + 1, and all old users will re-pop up the window to ask for
  /// consent next time they start (compliance requirements: consent needs to be obtained again
  /// after the change).
  static const String _keyPrivacyPolicyAcceptedVersion =
      'privacy_policy_accepted_version';

  static int getPrivacyPolicyAcceptedVersion() {
    return _prefs?.getInt(_keyPrivacyPolicyAcceptedVersion) ?? 0;
  }

  static Future<void> setPrivacyPolicyAcceptedVersion(int version) async {
    await _prefs?.setInt(_keyPrivacyPolicyAcceptedVersion, version);
  }

  static bool hasSelectedLanguage() {
    return _prefs?.getBool(_keyHasSelectedLanguage) ?? false;
  }

  static Future<void> setHasSelectedLanguage(bool val) async {
    await _prefs?.setBool(_keyHasSelectedLanguage, val);
  }

  // --- Text Editor Settings ---
  static bool getEditorWordWrap() {
    return _prefs?.getBool(_keyEditorWordWrap) ?? true;
  }

  static Future<void> saveEditorWordWrap(bool val) async {
    await _prefs?.setBool(_keyEditorWordWrap, val);
  }

  static bool getEditorShowLineNumbers() {
    return _prefs?.getBool(_keyEditorShowLineNumbers) ?? false;
  }

  static Future<void> saveEditorShowLineNumbers(bool val) async {
    await _prefs?.setBool(_keyEditorShowLineNumbers, val);
  }

  /// **History** preference key for "Whether the document should be opened read-only".
  ///
  /// ⚠️ **No longer being read**: The product specification has been changed to "Every time you
  /// open a document, you enter the view (read-only) mode. To edit, you must actively click the
  /// lock button to switch" (see `text_editor_screen.dart` and `_readOnly`). The read-write
  /// interface is only retained for compatibility with residual values in existing installations to
  /// avoid implicit inconsistencies when upgrading "old values are read but do not take effect";
  /// new code should no longer rely on it to determine the open mode.
  static bool getEditorReadOnly() {
    return _prefs?.getBool(_keyEditorReadOnly) ?? true;
  }

  static Future<void> saveEditorReadOnly(bool val) async {
    await _prefs?.setBool(_keyEditorReadOnly, val);
  }

  static String? getDefaultConflictResolution() {
    return _prefs?.getString('default_conflict_resolution');
  }

  static void saveDefaultConflictResolution(String? value) {
    if (value == null) {
      _prefs?.remove('default_conflict_resolution');
    } else {
      _prefs?.setString('default_conflict_resolution', value);
    }
  }

  // --- Lyric Search Source ---
  /// Preferred source for online lyrics search (auto / qq / kugou / lrclib; auto is default). Only
  /// store strings to avoid preferences_service's reverse dependence on the lyrics source
  /// enumeration. When the selected source cannot be found, LyricSearchService will automatically
  /// fall back to other sources in sequence.
  static const String _keyLyricSearchSource = 'lyric_search_source';

  static String? getLyricSearchSource() =>
      _prefs?.getString(_keyLyricSearchSource);

  static Future<void> saveLyricSearchSource(String sourceName) async =>
      _prefs?.setString(_keyLyricSearchSource, sourceName) ?? Future.value();

  // --- Lyric Animation Style ---
  /// Lyric animation style name (classic / typewriter / meteor / pv / echo / mixed; see
  /// LyricAnimationStyle; mixed is the default). Store only strings to avoid preferences_service
  /// reverse dependency style enumeration.
  static const String _keyLyricAnimationStyle = 'lyric_animation_style';

  static String? getLyricAnimationStyleName() =>
      _prefs?.getString(_keyLyricAnimationStyle);

  static Future<void> saveLyricAnimationStyleName(String styleName) async =>
      _prefs?.setString(_keyLyricAnimationStyle, styleName) ??
      Future.value();

  // --- Lyrics Display Mode ---
  /// Lyrics display mode: 0=off, 1=single line, 2=multi-line inline (half screen). Full screen (3)
  /// is transient and does not drop to the disk. Clamped at 0..2 when reading, outliers fall back
  /// to 2 (default half screen).
  static const String _keyLyricsDisplayMode = 'lyrics_display_mode';

  static int getLyricsDisplayMode() {
    final v = _prefs?.getInt(_keyLyricsDisplayMode) ?? 2;
    return (v >= 0 && v <= 2) ? v : 2;
  }

  static Future<void> saveLyricsDisplayMode(int mode) async =>
      _prefs?.setInt(_keyLyricsDisplayMode, mode) ?? Future.value();

  // --- Lyrics Colors ---
  /// Three colors of lyrics (null = follow the theme by default): [unplayed] Lyrics that have not
  /// been sung, the default is colorScheme.onSurface; [current] Words/lines being sung, the default
  /// theme accent color; [played] Lyrics that have been sung, the default theme accent color. Save
  /// ARGB int; delete key to restore default.
  static const String _keyLyricColorUnplayed = 'lyric_color_unplayed';
  static const String _keyLyricColorCurrent = 'lyric_color_current';
  static const String _keyLyricColorPlayed = 'lyric_color_played';

  static Color? getLyricColorUnplayed() {
    final v = _prefs?.getInt(_keyLyricColorUnplayed);
    return v == null ? null : Color(v);
  }

  static Color? getLyricColorCurrent() {
    final v = _prefs?.getInt(_keyLyricColorCurrent);
    return v == null ? null : Color(v);
  }

  static Color? getLyricColorPlayed() {
    final v = _prefs?.getInt(_keyLyricColorPlayed);
    return v == null ? null : Color(v);
  }

  static Future<void> saveLyricColorUnplayed(Color? color) async {
    if (color == null) {
      await _prefs?.remove(_keyLyricColorUnplayed);
    } else {
      await _prefs?.setInt(_keyLyricColorUnplayed, color.toARGB32());
    }
  }

  static Future<void> saveLyricColorCurrent(Color? color) async {
    if (color == null) {
      await _prefs?.remove(_keyLyricColorCurrent);
    } else {
      await _prefs?.setInt(_keyLyricColorCurrent, color.toARGB32());
    }
  }

  static Future<void> saveLyricColorPlayed(Color? color) async {
    if (color == null) {
      await _prefs?.remove(_keyLyricColorPlayed);
    } else {
      await _prefs?.setInt(_keyLyricColorPlayed, color.toARGB32());
    }
  }

  // --- Lyric Time Offset ---
  // Global offset + single override (if single is set, it will overwrite the global and only take effect on this song).
  // The unit is milliseconds; positive value = lyrics are delayed, negative value = lyrics are advanced. Range ±30s.
  static const String _keyLyricOffsetGlobal = 'lyric_offset_global';
  static const String _keyLyricOffsetPerSong = 'lyric_offset_per_song';
  static const int lyricOffsetMinMs = -30000;
  static const int lyricOffsetMaxMs = 30000;

  /// Global lyrics offset (milliseconds), default 0.
  static int getLyricOffsetGlobal() {
    final v = _prefs?.getInt(_keyLyricOffsetGlobal) ?? 0;
    return v.clamp(lyricOffsetMinMs, lyricOffsetMaxMs);
  }

  static Future<void> saveLyricOffsetGlobal(int ms) async {
    await _prefs?.setInt(
      _keyLyricOffsetGlobal,
      ms.clamp(lyricOffsetMinMs, lyricOffsetMaxMs),
    );
  }

  /// Single lyrics offset (milliseconds); null = not set (fallback global).
  static int? getLyricOffsetForSong(String audioPath) {
    if (audioPath.isEmpty) return null;
    final json = _prefs?.getString(_keyLyricOffsetPerSong);
    if (json == null) return null;
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      final v = map[audioPath];
      if (v is int) return v.clamp(lyricOffsetMinMs, lyricOffsetMaxMs);
      if (v is num) {
        return v.toInt().clamp(lyricOffsetMinMs, lyricOffsetMaxMs);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Save single lyrics offset (overrides global, only effective for [audioPath]).
  static Future<void> saveLyricOffsetForSong(String audioPath, int ms) async {
    if (audioPath.isEmpty) return;
    final json = _prefs?.getString(_keyLyricOffsetPerSong);
    Map<String, dynamic> map = {};
    if (json != null) {
      try {
        map = jsonDecode(json) as Map<String, dynamic>;
      } catch (_) {
        map = {};
      }
    }
    map[audioPath] = ms.clamp(lyricOffsetMinMs, lyricOffsetMaxMs);
    await _prefs?.setString(_keyLyricOffsetPerSong, jsonEncode(map));
  }

  /// Clear single offset (fall back to global).
  static Future<void> removeLyricOffsetForSong(String audioPath) async {
    if (audioPath.isEmpty) return;
    final json = _prefs?.getString(_keyLyricOffsetPerSong);
    if (json == null) return;
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      map.remove(audioPath);
      await _prefs?.setString(_keyLyricOffsetPerSong, jsonEncode(map));
    } catch (_) {}
  }

  // --- Lyric File Mappings ---
  static const String _keyLyricMappings = 'lyric_file_mappings';

  /// Get the lyrics file path corresponding to the audio file
  static String? getLyricMapping(String audioPath) {
    final json = _prefs?.getString(_keyLyricMappings);
    if (json == null) return null;
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      return map[audioPath] as String?;
    } catch (_) {
      return null;
    }
  }

  /// Save the mapping relationship between audio files and lyrics files
  static Future<void> saveLyricMapping(String audioPath, String lrcPath) async {
    final json = _prefs?.getString(_keyLyricMappings);
    Map<String, dynamic> map = {};
    if (json != null) {
      try {
        map = jsonDecode(json) as Map<String, dynamic>;
      } catch (_) {
        map = {};
      }
    }
    map[audioPath] = lrcPath;
    await _prefs?.setString(_keyLyricMappings, jsonEncode(map));
  }

  /// Remove lyrics mapping from audio files
  static Future<void> removeLyricMapping(String audioPath) async {
    final json = _prefs?.getString(_keyLyricMappings);
    if (json == null) return;
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      map.remove(audioPath);
      await _prefs?.setString(_keyLyricMappings, jsonEncode(map));
    } catch (_) {}
  }

  // --- Audio Playback Position Memory ---
  static const String _keyLastPlaybackPosition = 'last_playback_position';
  static const String _keyLastPlayedAudio = 'last_played_audio';

  /// Get the playback progress (milliseconds) of the audio file saved. Return null to indicate no
  /// record. Only the progress of the last played audio file is returned.
  static int? getPlaybackPosition(String audioPath) {
    final json = _prefs?.getString(_keyLastPlaybackPosition);
    if (json == null) return null;
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      final savedPath = map['path'] as String?;
      final position = map['position'];
      if (savedPath == audioPath && position != null) {
        if (position is int) return position;
        if (position is num) return position.toInt();
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Save the playback progress of audio files (milliseconds) Save only the progress of the last
  /// played audio file
  static Future<void> savePlaybackPosition(String audioPath, int positionMs) async {
    final map = {'path': audioPath, 'position': positionMs};
    await _prefs?.setString(_keyLastPlaybackPosition, jsonEncode(map));
  }

  /// Clear the playback progress record of the specified audio
  static Future<void> clearPlaybackPosition(String audioPath) async {
    final json = _prefs?.getString(_keyLastPlaybackPosition);
    if (json == null) return;
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      final savedPath = map['path'] as String?;
      if (savedPath == audioPath) {
        await _prefs?.remove(_keyLastPlaybackPosition);
      }
    } catch (_) {}
  }

  /// Get the last played audio information {path, title, artist}
  static Map<String, String>? getLastPlayedAudio() {
    final json = _prefs?.getString(_keyLastPlayedAudio);
    if (json == null) return null;
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      final path = map['path'] as String?;
      if (path == null || path.isEmpty) return null;
      return {
        'path': path,
        'title': map['title'] as String? ?? '',
        'artist': map['artist'] as String? ?? '',
      };
    } catch (_) {
      return null;
    }
  }

  /// Save the last played audio information
  static Future<void> saveLastPlayedAudio(String path, String title, String artist) async {
    final map = {'path': path, 'title': title, 'artist': artist};
    await _prefs?.setString(_keyLastPlayedAudio, jsonEncode(map));
  }

  // --- Video Playback Position Memory ---
  static const String _keyVideoPlaybackPositions = 'video_playback_positions';
  static const String _keyLastPlayedVideo = 'last_played_video';
  static const String _keyVideoCustomAspectRatio = 'video_custom_aspect_ratio';
  static const String _keySubtitleFontSize = 'video_subtitle_font_size';
  static const String _keySubtitlePosition = 'video_subtitle_position';
  static const String _keySubtitleNoBackground = 'video_subtitle_no_background';
  static const String _keyVideoHwdec = 'video_hwdec'; // true=hard solution (auto-safe), false=soft solution (no)
  static const String _keyVideoProgressAlwaysShow = 'video_progress_always_show';
  static const String _keyVideoPlaybackSpeed = 'video_playback_speed';
  static const String _keyVideoLongPressSpeed = 'video_long_press_speed';
  static const String _keyVideoBrightnessOnLeft = 'video_brightness_on_left';
  static const String _keyVideoVolume = 'video_volume';
  static const String _keyImageFitMode = 'image_fit_mode'; // 0=Adapt to width (contained) 1=Adapt to height 2=Original size
  static const String _keyVideoBackgroundMode = 'video_background_mode';

  /// Get the video decoding method: true=hard decoding, false=soft decoding, default true (hard
  /// decoding)
  static bool getUseHardwareDecode({bool defaultValue = true}) {
    return _prefs?.getBool(_keyVideoHwdec) ?? defaultValue;
  }

  /// Save video decoding method: true=hard decoding, false=soft decoding
  static Future<void> saveUseHardwareDecode(bool useHardware) async {
    await _prefs?.setBool(_keyVideoHwdec, useHardware);
  }

  /// Get the playback progress (milliseconds) of the video file saved, return null to indicate no
  /// record
  static int? getVideoPlaybackPosition(String videoPath) {
    final json = _prefs?.getString(_keyVideoPlaybackPositions);
    if (json == null) return null;
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      final pos = map[videoPath];
      if (pos is int) return pos;
      if (pos is num) return pos.toInt();
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Save the playback progress of the video file (milliseconds)
  static Future<void> saveVideoPlaybackPosition(String videoPath, int positionMs) async {
    final json = _prefs?.getString(_keyVideoPlaybackPositions);
    Map<String, dynamic> map = {};
    if (json != null) {
      try {
        map = jsonDecode(json) as Map<String, dynamic>;
      } catch (_) {
        map = {};
      }
    }
    map[videoPath] = positionMs;
    await _prefs?.setString(_keyVideoPlaybackPositions, jsonEncode(map));
  }

  /// Clear the playback progress record of the specified video
  static Future<void> clearVideoPlaybackPosition(String videoPath) async {
    final json = _prefs?.getString(_keyVideoPlaybackPositions);
    if (json == null) return;
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      map.remove(videoPath);
      await _prefs?.setString(_keyVideoPlaybackPositions, jsonEncode(map));
    } catch (_) {}
  }

  /// Get the last played video information {path, title}
  static Map<String, String>? getLastPlayedVideo() {
    final json = _prefs?.getString(_keyLastPlayedVideo);
    if (json == null) return null;
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      final path = map['path'] as String?;
      if (path == null || path.isEmpty) return null;
      return {
        'path': path,
        'title': map['title'] as String? ?? '',
      };
    } catch (_) {
      return null;
    }
  }

  /// Save the last played video information
  static Future<void> saveLastPlayedVideo(String path, String title) async {
    final map = {'path': path, 'title': title};
    await _prefs?.setString(_keyLastPlayedVideo, jsonEncode(map));
  }

  /// Get the video custom scaling ratio, the default is 16:9
  static double getVideoCustomAspectRatio() {
    return _prefs?.getDouble(_keyVideoCustomAspectRatio) ?? 16 / 9;
  }

  /// Save video with custom zoom ratio
  static Future<void> saveVideoCustomAspectRatio(double value) async {
    await _prefs?.setDouble(_keyVideoCustomAspectRatio, value);
  }

  /// Get the subtitle font size, default 24
  static double getSubtitleFontSize() {
    return _prefs?.getDouble(_keySubtitleFontSize) ?? 24;
  }

  /// Save subtitle font size
  static Future<void> saveSubtitleFontSize(double value) async {
    await _prefs?.setDouble(_keySubtitleFontSize, value);
  }

  /// Get the subtitle vertical position (0-100, 100=bottom, 0=top), default 100
  static double getSubtitlePosition() {
    return _prefs?.getDouble(_keySubtitlePosition) ?? 100;
  }

  /// Save subtitle vertical position
  static Future<void> saveSubtitlePosition(double value) async {
    await _prefs?.setDouble(_keySubtitlePosition, value);
  }

  /// Get whether to remove the subtitle background (true=transparent and no background), default
  /// false
  static bool getSubtitleNoBackground() {
    return _prefs?.getBool(_keySubtitleNoBackground) ?? false;
  }

  /// Save subtitle background removal switch
  static Future<void> saveSubtitleNoBackground(bool value) async {
    await _prefs?.setBool(_keySubtitleNoBackground, value);
  }

  // --- Mapping of video files and manually added subtitles (persistent to avoid needing to re-add after exiting replay) ---
  static const String _keySubtitleMappings = 'video_subtitle_mappings';

  /// Get the manually specified external subtitle path for a video (returns null if none).
  static String? getSubtitleMapping(String videoPath) {
    final json = _prefs?.getString(_keySubtitleMappings);
    if (json == null) return null;
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      return map[videoPath] as String?;
    } catch (_) {
      return null;
    }
  }

  /// Save the manually specified external subtitle path for a video.
  static Future<void> saveSubtitleMapping(String videoPath, String subtitlePath) async {
    final json = _prefs?.getString(_keySubtitleMappings);
    Map<String, dynamic> map = {};
    if (json != null) {
      try {
        map = jsonDecode(json) as Map<String, dynamic>;
      } catch (_) {
        map = {};
      }
    }
    map[videoPath] = subtitlePath;
    await _prefs?.setString(_keySubtitleMappings, jsonEncode(map));
  }

  /// Get the permanent switch of the video progress bar, the default is false (the progress bar is
  /// also hidden when the control bar is hidden)
  static bool getVideoProgressAlwaysShow() {
    return _prefs?.getBool(_keyVideoProgressAlwaysShow) ?? false;
  }

  /// Save video progress bar resident switch
  static Future<void> saveVideoProgressAlwaysShow(bool value) async {
    await _prefs?.setBool(_keyVideoProgressAlwaysShow, value);
  }

  /// Get the default video playback speed, default 1.0
  static double getVideoPlaybackSpeed() {
    return _prefs?.getDouble(_keyVideoPlaybackSpeed) ?? 1.0;
  }

  /// Save the video and play it at double speed by default
  static Future<void> saveVideoPlaybackSpeed(double value) async {
    await _prefs?.setDouble(_keyVideoPlaybackSpeed, value);
  }

  /// Get the long press multiplier value, default 2.0 (issue #33 feedback: long press multiplier
  /// customization)
  static double getVideoLongPressSpeed() {
    return _prefs?.getDouble(_keyVideoLongPressSpeed) ?? 2.0;
  }

  /// Save the long press multiplier value
  static Future<void> saveVideoLongPressSpeed(double value) async {
    await _prefs?.setDouble(_keyVideoLongPressSpeed, value);
  }

  /// Whether to adjust the brightness by sliding up and down on the left side (default true: left
  /// brightness and right volume, consistent with mainstream players; false = left volume and right
  /// brightness, old version habit). issue #33 Feedback: Wish it was configurable.
  static bool getVideoBrightnessOnLeft() {
    return _prefs?.getBool(_keyVideoBrightnessOnLeft) ?? true;
  }

  /// Save the switch that slides up and down on the left to adjust the brightness.
  static Future<void> saveVideoBrightnessOnLeft(bool value) async {
    await _prefs?.setBool(_keyVideoBrightnessOnLeft, value);
  }

  /// Get the video volume (0-1), default 1.0
  static double getVideoVolume() {
    return _prefs?.getDouble(_keyVideoVolume) ?? 1.0;
  }

  /// Save video volume (0-1)
  static Future<void> saveVideoVolume(double value) async {
    await _prefs?.setDouble(_keyVideoVolume, value);
  }

  /// Get the image display mode: 0=Adapt to width (contained) 1=Adapt to height 2=Original size,
  /// default 0
  static int getImageFitMode() {
    return _prefs?.getInt(_keyImageFitMode) ?? 0;
  }

  /// Save image display mode
  static Future<void> saveImageFitMode(int value) async {
    await _prefs?.setInt(_keyImageFitMode, value);
  }

  /// Get the video background playback preference (remember the last selection), default false
  static bool getVideoBackgroundMode() {
    return _prefs?.getBool(_keyVideoBackgroundMode) ?? false;
  }

  /// Save video background playback preferences
  static Future<void> saveVideoBackgroundMode(bool value) async {
    await _prefs?.setBool(_keyVideoBackgroundMode, value);
  }

  /// Remove manual subtitle mapping from a video.
  static Future<void> removeSubtitleMapping(String videoPath) async {
    final json = _prefs?.getString(_keySubtitleMappings);
    if (json == null) return;
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      map.remove(videoPath);
      await _prefs?.setString(_keySubtitleMappings, jsonEncode(map));
    } catch (_) {}
  }

  // --- Drawer Section Expanded State ---
  static const String _keyDrawerSectionExpanded = 'drawer_section_expanded_';

  /// Get whether the drawer column is expanded, the default is folded (false)
  static bool getDrawerSectionExpanded(String sectionKey, {bool defaultValue = false}) {
    return _prefs?.getBool('$_keyDrawerSectionExpanded$sectionKey') ?? defaultValue;
  }

  /// Save drawer column expanded/collapsed state
  static Future<void> saveDrawerSectionExpanded(String sectionKey, bool expanded) async {
    await _prefs?.setBool('$_keyDrawerSectionExpanded$sectionKey', expanded);
  }

  // --- Pin browse action bar (issue #86) ---
  /// Fixed browsing action bar: The action bar no longer automatically collapses when scrolling
  /// after opening. Default false = maintain the existing "scroll and fold to make space" behavior,
  /// and old users will not feel comfortable upgrading.
  static const String _keyPinBrowseActionBar = 'pin_browse_action_bar';

  static bool getPinBrowseActionBar() =>
      _prefs?.getBool(_keyPinBrowseActionBar) ?? false;

  static Future<void> savePinBrowseActionBar(bool pinned) async {
    await _prefs?.setBool(_keyPinBrowseActionBar, pinned);
  }

  // --- Swipe-up-to-open Favorites (issue #85) ---
  /// Swipe up the bottom navigation bar/browse action bar to open the main switch for favorites. It
  /// is enabled by default; after it is disabled, accidental touches in system gesture navigation
  /// will no longer pop up the panel, and favorites can still be accessed from the drawer/global
  /// search.
  static const String _keySwipeUpToFavorites = 'swipe_up_to_favorites';

  /// Default is true: the behavior of old users remains unchanged after upgrading.
  static bool getSwipeUpToFavorites() =>
      _prefs?.getBool(_keySwipeUpToFavorites) ?? true;

  static Future<void> saveSwipeUpToFavorites(bool enabled) async {
    await _prefs?.setBool(_keySwipeUpToFavorites, enabled);
  }

  // --- Favorites Group Collapsed State ---
  static const String _keyFavoritesGroupCollapsed = 'favorites_group_collapsed';

  /// Get the collapsed collection group key collection (default empty collection = expand all)
  static Set<String> getFavoritesGroupCollapsed() {
    final str = _prefs?.getString(_keyFavoritesGroupCollapsed);
    if (str == null) return {};
    try {
      final decoded = jsonDecode(str) as List<dynamic>;
      return decoded.map((e) => e as String).toSet();
    } catch (_) {
      return {};
    }
  }

  /// Save the collapsed collection group key set
  static Future<void> saveFavoritesGroupCollapsed(Set<String> collapsed) async {
    await _prefs?.setString(_keyFavoritesGroupCollapsed, jsonEncode(collapsed.toList()));
  }

  // --- Categories Grid Columns ---
  static const String _keyCategoriesGridColumns = 'categories_grid_columns';

  /// Whether the "Custom" entry at the end of the category page grid is visible (enabled by
  /// default)
  static const String _keyCustomEntryVisible = 'custom_entry_visible';

  static bool getCustomEntryVisible({bool defaultValue = true}) {
    return _prefs?.getBool(_keyCustomEntryVisible) ?? defaultValue;
  }

  static Future<void> saveCustomEntryVisible(bool visible) async {
    await _prefs?.setBool(_keyCustomEntryVisible, visible);
  }

  /// Get the number of grid columns on the category page, default is 3 columns
  static int getCategoriesGridColumns({int defaultValue = 3}) {
    return _prefs?.getInt(_keyCategoriesGridColumns) ?? defaultValue;
  }

  /// Save the number of grid columns on the category page
  static Future<void> saveCategoriesGridColumns(int columns) async {
    await _prefs?.setInt(_keyCategoriesGridColumns, columns);
  }

  /// Card style: 1 = minimalist (default), 0 = border only.
  ///
  /// Only affects the decorative layer (background color/border/shadow) of the grid card. The icon,
  /// title, count and description are all retained - for users to compare whether "with card frame"
  /// or "pure icon text" is clearer.
  static const String _keyCategoryCardStyle = 'category_card_style';

  static int getCategoryCardStyle({int defaultValue = 1}) {
    return _prefs?.getInt(_keyCategoryCardStyle) ?? defaultValue;
  }

  static Future<void> saveCategoryCardStyle(int style) async {
    await _prefs?.setInt(_keyCategoryCardStyle, style);
  }


  // --- Bottom nav tab customization ---
  // The 2/3 slot of the bottom navigation can be replaced by any entry in the custom shortcut page (the 1/2 "Category/Browse" is the sliding axis, fixed).
  // Configuration format JSON: {"type":"builtin","key":"tab_transfers"|"tab_settings"}
  // {"type":"category","key":"<category labelKey>"}
  // {"type":"shortcut","key":"<custom shortcut id>"}
  static const String _keyBottomTabSlot0 = 'bottom_tab_slot0';
  static const String _keyBottomTabSlot1 = 'bottom_tab_slot1';
  static const String _keyBottomTabSlot2 = 'bottom_tab_slot2';
  static const String _keyBottomTabSlot3 = 'bottom_tab_slot3';
  // Slot 5 (index 4): Closed by default; the "Toolbox" is displayed when it is enabled and not configured.
  static const String _keyBottomTabSlot4 = 'bottom_tab_slot4';

  static String _bottomTabSlotKey(int slot) {
    switch (slot) {
      case 0:
        return _keyBottomTabSlot0;
      case 1:
        return _keyBottomTabSlot1;
      case 3:
        return _keyBottomTabSlot3;
      case 4:
        return _keyBottomTabSlot4;
      default:
        return _keyBottomTabSlot2;
    }
  }

  /// Read the bottom navigation slot configuration; if not configured or damaged, return null (that
  /// is, the default built-in page).
  static Map<String, String>? getBottomTabSlotConfig(int slot) {
    final key = _bottomTabSlotKey(slot);
    final str = _prefs?.getString(key);
    if (str == null || str.isEmpty) return null;
    try {
      final decoded = jsonDecode(str) as Map<String, dynamic>;
      final type = decoded['type'] as String?;
      final k = decoded['key'] as String?;
      if (type == null || k == null || k.isEmpty) return null;
      return {'type': type, 'key': k};
    } catch (_) {
      return null;
    }
  }

  /// Save the bottom navigation slot configuration; pass null to restore the default built-in page.
  static Future<void> saveBottomTabSlotConfig(
    int slot,
    Map<String, String>? config,
  ) async {
    final key = _bottomTabSlotKey(slot);
    if (config == null) {
      await _prefs?.remove(key);
    } else {
      await _prefs?.setString(key, jsonEncode(config));
    }
  }

  /// Whether the slot is displayed in the bottom navigation bar ("Off" can be selected on the
  /// "Custom Entry" selection page).
  ///
  /// "Slot switch" and "Which page is configured in the slot" are two orthogonal dimensions:
  /// closing only affects visibility and does not clear the original configuration; reselecting the
  /// page is considered to be reopened (overwrite configuration + set to true). Here, an
  /// independent bool key is used instead of encoding "off" into the sentinel value of the slot
  /// configuration: [getBottomTabSlotConfig] The semantics of returning null is "not configured =
  /// default built-in page". Mixing in sentinels will cause all call points that judge the default
  /// page by null to be subject to special penalties.
  ///
  /// Default: Slots 1-4 (index 0-3) are on, slot 5 (index 4) is off - old users do not have this
  /// key, and the default value read is the old behavior (the original 4 slots are displayed as
  /// they are), without any migration.
  static String _bottomTabSlotEnabledKey(int slot) =>
      'bottom_tab_slot${slot}_enabled';

  static bool getBottomTabSlotEnabled(int slot) {
    // Only slot 5 is turned off by default, and the rest are turned on by default.
    return _prefs?.getBool(_bottomTabSlotEnabledKey(slot)) ?? slot != 4;
  }

  static Future<void> saveBottomTabSlotEnabled(int slot, bool enabled) async {
    await _prefs?.setBool(_bottomTabSlotEnabledKey(slot), enabled);
  }

  /// Clear the custom value of the slot switch and return to the default (1-4 on, 5 off). Called
  /// when selecting the page "Restore Default".
  static Future<void> clearBottomTabSlotEnabled(int slot) async {
    await _prefs?.remove(_bottomTabSlotEnabledKey(slot));
  }

  /// Bottom navigation bar master switch (custom shortcut page configuration): When closed, the
  /// bottom 4-tab is folded and hidden, and is enabled by default.
  static const String _keyBottomNavBarEnabled = 'bottom_nav_bar_enabled';

  static bool getBottomNavBarEnabled({bool defaultValue = true}) {
    return _prefs?.getBool(_keyBottomNavBarEnabled) ?? defaultValue;
  }

  static Future<void> saveBottomNavBarEnabled(bool enabled) async {
    await _prefs?.setBool(_keyBottomNavBarEnabled, enabled);
  }

  /// "Navigation Bar Permanent": Whether to keep the bottom 4-tab displayed on other (in-shell)
  /// pages. It is turned off by default. After closing, pages entered from category pages/drawers,
  /// etc. revert to full page full screen (old behavior).
  static const String _keyPersistentTabBar = 'persistent_tab_bar';

  static bool getPersistentTabBar({bool defaultValue = false}) {
    return _prefs?.getBool(_keyPersistentTabBar) ?? defaultValue;
  }

  static Future<void> savePersistentTabBar(bool enabled) async {
    await _prefs?.setBool(_keyPersistentTabBar, enabled);
  }

  /// "Navigation bar opacity" (issue #42: The bottom bar under dark themes is too transparent and
  /// needs to be adjustable/closed).
  ///
  /// Value = **effective opacity** of the bottom bar glass layer** 0.20~1.00; `null` means "not
  /// set", and is rendered according to the theme default value by the place of use - dark 0.42
  /// (glass look and feel starting from v3.5.9), light 0.90 (theme color mixed with white). This
  /// new setting **does not change the default appearance** for any old users, and only users who
  /// actively drag the slider will write the real value.
  ///
  /// 1.00 = Completely opaque (pure solid background): At this time, the background blur will be
  /// skipped when used (BackdropFilter is purely wasteful under the opaque panel, and is
  /// recalculated frame by frame when the list is scrolled, which is one of the sources of stuck
  /// browsing pages).
  ///
  /// The key names and the "Navigation Bar" switch (`bottom_nav_bar_enabled`) are deliberately
  /// separated: one is visibility and the other is appearance. They are not related to each other
  /// and will not cover each other during upgrades.
  static const String _keyNavBarOpacity = 'nav_bar_opacity';

  /// The default opacity of the bottom bar: 100% (completely solid).
  ///
  /// Starting from v3.6.5, the default has been changed to solid background (users reported that
  /// solid background is better readable in dark/light colors, and solid background will skip the
  /// BackdropFilter in the entire layer, and the scrolling performance is also better); users who
  /// want a glass look can lower it themselves through the slider.
  static const double kNavBarDefaultOpacity = 1.0;

  /// Lower limit of the slider: If it is lower, it will be almost completely transparent, and the
  /// text in the bottom column will be mixed with the content, losing readability.
  static const double kNavBarMinOpacity = 0.20;

  /// Reads the saved opacity; returns `null` if not set (theme default from where used).
  static double? getNavBarOpacity() {
    final v = _prefs?.getDouble(_keyNavBarOpacity);
    if (v == null) return null;
    return v.clamp(kNavBarMinOpacity, 1.0);
  }

  static Future<void> saveNavBarOpacity(double opacity) async {
    await _prefs?.setDouble(
      _keyNavBarOpacity,
      opacity.clamp(kNavBarMinOpacity, 1.0),
    );
  }

  /// Clear custom opacity and restore "Follow theme default".
  static Future<void> clearNavBarOpacity() async {
    await _prefs?.remove(_keyNavBarOpacity);
  }

  /// The insertion position of the custom entry ("Custom" switch) in the category list (0.. number
  /// of categories, equal to number of categories = end). Default -1 = not set (the places of use
  /// are processed at the end of the category number) to prevent newly installed user-defined cards
  /// from running to the front.
  static const String _keyCustomEntryPosition = 'custom_entry_position';

  static int getCustomEntryPosition({int defaultValue = -1}) {
    return _prefs?.getInt(_keyCustomEntryPosition) ?? defaultValue;
  }

  static Future<void> saveCustomEntryPosition(int position) async {
    await _prefs?.setInt(_keyCustomEntryPosition, position);
  }

  /// Rename display name for custom portal (empty = use l10n "custom").
  static const String _keyCustomEntryLabel = 'custom_entry_label';

  static String? getCustomEntryLabel() {
    final v = _prefs?.getString(_keyCustomEntryLabel);
    return (v == null || v.isEmpty) ? null : v;
  }

  static Future<void> saveCustomEntryLabel(String label) async {
    await _prefs?.setString(_keyCustomEntryLabel, label);
  }

  // --- System entrance (transfer/setting): Category page card display switch + rename display name ---
  static const String _keyTransfersEntryVisible = 'transfers_entry_visible';
  static const String _keySettingsEntryVisible = 'settings_entry_visible';
  static const String _keyTransfersEntryLabel = 'transfers_entry_label';
  static const String _keySettingsEntryLabel = 'settings_entry_label';

  static bool getTransfersEntryVisible() {
    return _prefs?.getBool(_keyTransfersEntryVisible) ?? true;
  }

  static Future<void> saveTransfersEntryVisible(bool v) async {
    await _prefs?.setBool(_keyTransfersEntryVisible, v);
  }

  static bool getSettingsEntryVisible() {
    // Off by default: The setting entrance is not displayed in the card area of the category page (can be entered from the left drawer/custom shortcut page)
    return _prefs?.getBool(_keySettingsEntryVisible) ?? false;
  }

  static Future<void> saveSettingsEntryVisible(bool v) async {
    await _prefs?.setBool(_keySettingsEntryVisible, v);
  }

  static String? getTransfersEntryLabel() {
    final v = _prefs?.getString(_keyTransfersEntryLabel);
    return (v == null || v.isEmpty) ? null : v;
  }

  static Future<void> saveTransfersEntryLabel(String label) async {
    await _prefs?.setString(_keyTransfersEntryLabel, label);
  }

  static String? getSettingsEntryLabel() {
    final v = _prefs?.getString(_keySettingsEntryLabel);
    return (v == null || v.isEmpty) ? null : v;
  }

  static Future<void> saveSettingsEntryLabel(String label) async {
    await _prefs?.setString(_keySettingsEntryLabel, label);
  }

  // --- Unified order (full_grid_order): classification label + complete sequence of system entry tags,
  // The configuration area list is shared with the category page grid. Dragging on either side will synchronize in both directions ---
  static const String _keyFullGridOrder = 'full_grid_order';

  /// System entry tag
  static const String sysCustomKey = '__sys_custom__';
  static const String sysTransfersKey = '__sys_transfers__';
  static const String sysSettingsKey = '__sys_settings__';

  static bool isSysEntryKey(String key) =>
      key == sysCustomKey ||
      key == sysTransfersKey ||
      key == sysSettingsKey;

  static List<String>? getFullGridOrder() {
    final v = _prefs?.getStringList(_keyFullGridOrder);
    return (v == null || v.isEmpty) ? null : v;
  }

  static Future<void> saveFullGridOrder(List<String> order) async {
    await _prefs?.setStringList(_keyFullGridOrder, order);
  }

  /// Parsing unified order: When not set, the default is generated based on base (classification
  /// order) + system entry. Default tail order: Transfer → Customize → Settings (Settings are
  /// turned off by default and not displayed; customization is at the bottom of the category page).
  static List<String> resolveFullOrder(List<String> base) {
    final saved = getFullGridOrder();
    if (saved != null && saved.isNotEmpty) return saved;
    final order = [...base];
    order.addAll([sysTransfersKey, sysCustomKey, sysSettingsKey]);
    return order;
  }
  // --- Favorites ---
  static const String _keyFavorites = 'favorites';

  static List<Map<String, dynamic>> getFavorites() {
    final str = _prefs?.getString(_keyFavorites);
    if (str == null) return [];
    try {
      final decoded = jsonDecode(str) as List<dynamic>;
      return decoded.map((e) => Map<String, dynamic>.from(e)).toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> saveFavorites(List<Map<String, dynamic>> list) async {
    await _prefs?.setString(_keyFavorites, jsonEncode(list));
  }
}
