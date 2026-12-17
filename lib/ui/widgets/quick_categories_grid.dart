import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../providers/media_provider.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/preferences_service.dart';
import '../../services/build_trigger_counter.dart';
import '../../services/webdav_debug_log.dart';
import '../../services/network_connections_service.dart';
import '../screens/media_category_screen.dart';
import '../screens/internal_file_picker_screen.dart';
import '../screens/storage_analyzer/app_manager_screen.dart';
import '../../models/media_type.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'nav_bar_settings_sheet.dart';
import 'liquid_pressable.dart';
import '../navigation/shell_navigator.dart';
import '../../core/utils.dart';

import '../screens/all_recent_files_screen.dart';
import '../screens/storage_analyzer/storage_analyzer_screen.dart';
import '../screens/toolbox_screen.dart';
import '../screens/recycle_bin_screen.dart';
import '../screens/backup_settings_screen.dart';
import '../../services/recycle_bin_service.dart';

/// The card spacing of the category grid (the same value for the top, bottom, left and right; the
/// same as before optimization, do not increase it separately).
const double _kCategoryGridSpacing = 2.0;

/// Large screen adaptation (issue #76): When the available width of the grid is ≥ this value
/// (tablet/landscape/e-ink display), if the cards laid out according to the number of columns
/// selected by the user exceed [_kMaxCategoryCardWidth], the number of columns will be
/// automatically increased to push the cards back to a reasonable width - otherwise, when the
/// 10-inch tablet has 3 columns, each card will be ~250dp wide, and the icon will be enlarged to
/// ~75dp according to "card width × ratio", giving a oversized appearance. If the width on the
/// phone does not reach the threshold, the number of columns selected by the user will take effect
/// as it is, and there will be no change in behavior.
const double _kWideGridMinWidth = 600.0;
const double _kMaxCategoryCardWidth = 160.0;
const int _kMaxCategoryColumns = 8;

/// The "effective number of columns" of the category grid. build (generating gridDelegate) and
/// _updateDrag (drag
/// hit-testing-testing-testing-testing-testing-testing-testing-testing-testing-testing-testing)
/// **must share** the same input parameter to call this function, otherwise the desynchronization
/// of the two column numbers will cause the drag sorting to be misaligned.
int _effectiveGridColumns(int configured, double gridWidth) {
  if (gridWidth < _kWideGridMinWidth) return configured;
  var columns = configured;
  while (columns < _kMaxCategoryColumns &&
      (gridWidth - (columns - 1) * _kCategoryGridSpacing) / columns >
          _kMaxCategoryCardWidth) {
    columns++;
  }
  return columns;
}

/// Category grid geometry: The card width and row height are derived from the **grid available
/// width** (= GridView's RenderBox width, that is, the width after deducting the outer left and
/// right padding) and the number of columns.
///
/// Put it in the **top level** instead of a certain class: the two places where it is used
/// (`_QuickCategoriesGridState.build` and `_QuickCategoriesGridState._updateDrag`) are in the State
/// class, and State is not a subclass of `QuickCategoriesGrid`, and its static members cannot be
/// directly accessed; top-level private members can be directly called anywhere in this library.
///
/// ⚠️ `build` (generating gridDelegate) and `_updateDrag` (drag
/// hit-testing-testing-testing-testing-testing-testing-testing-testing-testing-testing-testing
/// calculation) **must share** it: Once the two formulas are out of sync, the row/column
/// hit-testing of drag sorting will be misaligned.
///
/// The row height is deliberately **anchored to the "before optimization" benchmark** (the left and
/// right padding of the outer layer was originally 16 and is now 8, a difference of 16dp ⇒ deduct
/// this 16.0 during back calculation): after the margins are narrowed, the card will become wider.
/// If the row height follows the width (childAspectRatio), the row height of 3 columns will
/// increase from 108dp to 113dp, and the cumulative excess of 6 rows will be by 30+dp, the last
/// line is squeezed out of the screen and needs to be pulled down to see it. After anchoring, "less
/// left and right white space" is only reflected in the width of the card, and the vertical
/// occupancy is exactly the same as before optimization.
({double itemWidth, double rowHeight}) _gridMetrics(
  double gridWidth,
  int columns,
) {
  final itemWidth =
      (gridWidth - (columns - 1) * _kCategoryGridSpacing) / columns;
  final legacyItemWidth =
      (gridWidth - 16.0 - (columns - 1) * _kCategoryGridSpacing) / columns;
  final baseRatio = columns == 4
      ? 0.78
      : (columns == 3 ? 1.0 : 1.30);
  return (itemWidth: itemWidth, rowHeight: legacyItemWidth / baseRatio);
}

class QuickCategoriesGrid extends StatefulWidget {
  final Function(int) onNavigateTab;
  final bool showTitle;

  /// ⚠️ This grid is not responsible for scrolling, nor is it allowed to determine anything other
  /// than the row height of the card.
  ///
  /// Pitfalls (v2.1.7): The top level of the grid's build is `Padding > Column`, and `Column` will give
  /// Non-flex children have **unbounded height** (maxHeight = ∞). so:
  /// ① Stuff `SingleChildScrollView` inside the grid, and the height of the visual area it gets will be equal to the height of the content
  /// ⇒ **Can never scroll**, the excess part is cut off by Column (shown as "2 columns/after adding more shortcuts"
  /// The bottom card cannot be seen and cannot be pulled up");
  /// ② If you want to eliminate the blank space by "passing in the available height and inverting the row height", the row height will be calculated incorrectly when the number of columns changes.
  ///
  /// Conclusion: The scrolling and "top breathing space" are all given to the **height-bounded
  /// outer layer** (see `home_screen._buildHomeTab` and `SingleChildScrollView`). This component
  /// only outputs a fixed proportion of the card row height based on the number of columns.
  const QuickCategoriesGrid({
    super.key,
    required this.onNavigateTab,
    this.showTitle = true,
  });

  static Map<String, Map<String, dynamic>> getAllCategoriesMap(
    BuildContext context,
    bool isDark,
    Function(int) onNavigateTab,
  ) {
    final mediaProvider = Provider.of<MediaProvider>(context, listen: false);
    final fileManager = Provider.of<FileManagerProvider>(
      context,
      listen: false,
    );
    final l10n = L10n.of(context);

    // Auxiliary: For classification combinations with scanned data, "size (quantity)" text, return 0 when both are 0.
    String formatSizeCount(String categoryKey) {
      final size = mediaProvider.getCategoryTotalSize(categoryKey);
      final count = mediaProvider.getCategoryItemCount(categoryKey);
      // If the size is not cached and count is 0, it will degrade to only displaying the number (not to mislead the user when starting the scan for the first time).
      if (size <= 0) return '$count';
      return '${FileUtils.formatBytes(size, 1)} ($count)';
    }

    // "Storage" category: Summarize the used/total amount of the first internal volume (reference picture: 118 GB / 128 GB)
    String storageCountText = l10n.msg21cefa9b; // Default fallback text
    try {
      if (fileManager.storageVolumes.isNotEmpty) {
        final v = fileManager.storageVolumes.firstWhere(
          (vol) => vol.isInternal,
          orElse: () => fileManager.storageVolumes.first,
        );
        final total = v.totalBytes;
        final used = v.usedBytes;
        if (total > 0) {
          storageCountText =
              '${FileUtils.formatBytes(used, 1)} / ${FileUtils.formatBytes(total, 1)}';
        }
      }
    } catch (_) {}

    // The background unifies the primary color of the theme; the icons themselves use different hue colors to distinguish each category
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final categoryColor = theme.colorScheme.primary; // Background color (unified)
    // Icon color: unified saturation and brightness, different hues to ensure visual harmony
    Color iconColor(double hue) => HSLColor.fromAHSL(
      1.0,
      hue,
      isDark ? 0.6 : 0.5,
      isDark ? 0.6 : 0.55,
    ).toColor();

    final map = <String, Map<String, dynamic>>{
      'System': {
        'label': l10n.cat_system,
        'icon': Broken.cpu,
        'color': categoryColor,
        'iconColor': iconColor(0), // red
        'count': l10n.cat_manage,
        'isCustom': false,
        'action': () {
          fileManager.setRootPath('/');
          fileManager.loadDirectory('/');
          onNavigateTab(1);
        },
      },
      'Storage': {
        'label': l10n.cat_storage_volume,
        'icon': Broken.folder_open,
        'color': categoryColor,
        'iconColor': iconColor(210), // blue
        'count': storageCountText,
        'isCustom': false,
        'action': () {
          final internalVolume = fileManager.storageVolumes.isNotEmpty
              ? fileManager.storageVolumes.firstWhere(
                  (v) => v.isInternal,
                  orElse: () => fileManager.storageVolumes.first,
                )
              : StorageVolume(
                  name: 'Internal Storage',
                  path: '/storage/emulated/0',
                  isInternal: true,
                );
          fileManager.loadDirectory(internalVolume.path);
          onNavigateTab(1);
        },
      },
      'Images': {
        'label': l10n.cat_images,
        'icon': Broken.camera,
        'color': categoryColor,
        'iconColor': iconColor(270), // purple
        'count': formatSizeCount('Images'),
        'isCustom': false,
        'pageBuilder': () => MediaCategoryScreen(
          mediaType: MediaType.images,
          onNavigateTab: onNavigateTab,
        ),
      },
      'Videos': {
        'label': l10n.cat_videos,
        'icon': Broken.video,
        'color': categoryColor,
        'iconColor': iconColor(330), // rose red
        'count': formatSizeCount('Videos'),
        'isCustom': false,
        'pageBuilder': () => MediaCategoryScreen(
          mediaType: MediaType.videos,
          onNavigateTab: onNavigateTab,
        ),
      },
      'Audio': {
        'label': l10n.cat_audios,
        'icon': Broken.music,
        'color': categoryColor,
        'iconColor': iconColor(30), // orange
        'count': formatSizeCount('Audio'),
        'isCustom': false,
        'pageBuilder': () => MediaCategoryScreen(
          mediaType: MediaType.audios,
          onNavigateTab: onNavigateTab,
        ),
      },
      'Documents': {
        'label': l10n.cat_documents,
        'icon': Broken.document,
        'color': categoryColor,
        'iconColor': iconColor(200), // cyan
        'count': formatSizeCount('Documents'),
        'isCustom': false,
        'pageBuilder': () => MediaCategoryScreen(
          mediaType: MediaType.documents,
          onNavigateTab: onNavigateTab,
        ),
      },
      'Archives': {
        'label': l10n.msgc806d0fa,
        'icon': Broken.box,
        'color': categoryColor,
        'iconColor': iconColor(170), // Green
        'count': formatSizeCount('Archives'),
        'isCustom': false,
        'pageBuilder': () => MediaCategoryScreen(
          mediaType: MediaType.archives,
          onNavigateTab: onNavigateTab,
        ),
      },
      'Download': {
        'label': l10n.cat_downloads,
        'icon': Broken.document_download,
        'color': categoryColor,
        'iconColor': iconColor(120), // green
        'count': formatSizeCount('Download'),
        'isCustom': false,
        'pageBuilder': () => MediaCategoryScreen(
          mediaType: MediaType.downloads,
          onNavigateTab: onNavigateTab,
        ),
      },
      'APKs': {
        'label': l10n.msg03070d08,
        'icon': Icons.android_rounded,
        'color': categoryColor,
        'iconColor': iconColor(140), // Android Green
        'count': formatSizeCount('APKs'),
        'isCustom': false,
        'pageBuilder': () => MediaCategoryScreen(
          mediaType: MediaType.apks,
          onNavigateTab: onNavigateTab,
        ),
      },
      'Screenshots': {
        'label': l10n.cat_screenshots,
        'icon': Broken.image,
        'color': categoryColor,
        'iconColor': iconColor(300), // magenta
        'count': formatSizeCount('Screenshots'),
        'isCustom': false,
        'pageBuilder': () => MediaCategoryScreen(
          mediaType: MediaType.screenshots,
          onNavigateTab: onNavigateTab,
        ),
      },
      'Recent': {
        'label': l10n.cat_recent,
        'icon': Broken.clock,
        'color': categoryColor,
        'iconColor': iconColor(240), // indigo
        'count': formatSizeCount('Recent'),
        'isCustom': false,
        'pageBuilder': () => AllRecentFilesScreen(onNavigateTab: onNavigateTab),
      },
      'Toolbox': {
        'label': l10n.cat_toolbox,
        'icon': Icons.home_repair_service,
        'color': categoryColor,
        'iconColor': iconColor(70), // Orange
        'count': l10n.cat_toolbox_desc,
        'isCustom': false,
        'pageBuilder': () => const ToolboxScreen(),
      },
      'Apps': {
        'label': l10n.cat_apps,
        'icon': Broken.mobile,
        'color': categoryColor,
        'iconColor': iconColor(140), // green grass
        'count': l10n.cat_manage,
        'isCustom': false,
        'pageBuilder': () => const AppManagerScreen(),
      },
      // Note: "Settings" is no longer a category page card (it has been moved to the "My" page at the bottom of the homepage since v2.1.7).
      // Do not restore the 'Settings' definition here - otherwise it will reappear in the category page and customization panel.
      'Backup/Restore': {
        'label': l10n.cat_backup_restore,
        'icon': Broken.save_2,
        'color': categoryColor,
        'iconColor': iconColor(160), // Green
        'count': l10n.cat_backup_restore_desc,
        'isCustom': false,
        'pageBuilder': () => const BackupSettingsScreen(),
      },
      'Space': {
        'label': l10n.cat_storage,
        'icon': Broken.chart_square,
        'color': categoryColor,
        'iconColor': iconColor(220), // sky blue
        'count': l10n.cat_clean,
        'isCustom': false,
        'pageBuilder': () => const StorageAnalyzerScreen(),
      },
      'Recycle Bin': {
        'label': l10n.ui_recycle_bin,
        'icon': Broken.trash,
        'color': categoryColor,
        'iconColor': isDark
            ? Colors.blueGrey.shade300
            : Colors.blueGrey, // Blue gray (neutral)
        'count': '${RecycleBinService.getTrashItems().length}',
        'isCustom': false,
        'pageBuilder': () => const RecycleBinScreen(),
      },
    };

    for (final cs in mediaProvider.customShortcuts) {
      map[cs.id] = {
        'label': cs.label,
        'icon': cs.isDirectory ? Broken.folder : Broken.document,
        'color': categoryColor,
        'iconColor': iconColor(150), // mint green
        'count': cs.isDirectory
            ? L10n.of(context).msg1f4c1042
            : L10n.of(context).ui_file,
        'isCustom': true,
        'path': cs.path,
        'action': () {
          if (cs.isDirectory) {
            final fileManager = context.read<FileManagerProvider>();
            fileManager.loadDirectory(cs.path);
            onNavigateTab(1);
          } else {
            final fileManager = context.read<FileManagerProvider>();
            fileManager.openFile(context, cs.path);
          }
        },
      };
    }

    // Generate action for all items with pageBuilder but no action (compatible with old callers such as drawer)
    for (final entry in map.entries) {
      final cat = entry.value;
      if (cat['action'] == null && cat['pageBuilder'] != null) {
        final pageBuilder = cat['pageBuilder'] as Widget Function();
        cat['action'] = () => ShellNavigator.push(
          context,
          MaterialPageRoute(builder: (_) => pageBuilder()),
        );
      }
    }

    // Apply custom labels
    for (final entry in map.entries) {
      final key = entry.key;
      if (mediaProvider.customCategoryLabels.containsKey(key)) {
        entry.value['label'] = mediaProvider.customCategoryLabels[key];
      }
    }

    return map;
  }

  static void showCustomizeDialog(
    BuildContext context, [
    Function(int)? onNavigateTab,
    String? expandLabelKey,
  ]) {
    final theme = Theme.of(context);
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      // The inner layer already has a DraggableScrollableSheet responsible for dragging and adjusting the height; the outer layer modal drags and opens again.
      // It will compete with the scrolling gesture of the inner list, and when it is pulled down to the top, it will be recognized as "closing the dialog".
      // After turning off the outer drag, the inner drag is still available, and it will not turn off accidentally when scrolling to the bottom/top.
      enableDrag: false,
      backgroundColor: theme.scaffoldBackgroundColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (context) {
        return _CustomizeCategoriesSheet(
          onNavigateTab:
              onNavigateTab ??
              (index) {
                Navigator.popUntil(context, (route) => route.isFirst);
              },
          initialExpandLabelKey: expandLabelKey,
        );
      },
    );
  }

  /// Bottom navigation slot selector (long press the bottom tab or call the custom shortcut page
  /// configuration area): Candidate = Transfer/Settings (can be restored to default) + all entries
  /// of the category page (built-in + custom shortcuts). Return the selected configuration; null =
  /// cancel; {'type':'reset'} = restore the default built-in page.
  static Future<Map<String, String>?> showBottomTabPicker(
    BuildContext context, {
    required int slot,
    Map<String, String>? current,
  }) {
    final theme = Theme.of(context);
    return showModalBottomSheet<Map<String, String>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: theme.scaffoldBackgroundColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) {
        final l10n = L10n.of(sheetContext);
        final isDark = Theme.of(sheetContext).brightness == Brightness.dark;
        final allMap = getAllCategoriesMap(sheetContext, isDark, (index) {});
        // Candidates: Built-in Category/File/Transfer/Settings + All entrances to category pages (built-in category/custom shortcut)
        final options = <Map<String, dynamic>>[
          {
            'type': 'builtin',
            'key': 'tab_categories',
            'label': l10n.cat_quick_categories,
            'icon': Broken.category,
          },
          {
            'type': 'builtin',
            'key': 'tab_files',
            'label': l10n.ui_file,
            'icon': Broken.folder,
          },
          {
            'type': 'builtin',
            'key': 'tab_transfers',
            'label': l10n.ui_transfers,
            'icon': Broken.link,
          },
          {
            'type': 'builtin',
            'key': 'tab_settings',
            'label': l10n.cat_settings,
            'icon': Broken.setting_2,
          },
          {
            'type': 'builtin',
            'key': 'tab_recent',
            'label': l10n.cat_recent,
            'icon': Broken.clock,
          },
          {
            'type': 'custom_entry',
            'key': 'custom_entry',
            'label':
                PreferencesService.getCustomEntryLabel() ??
                l10n.ui_show_custom_entry,
            'icon': Broken.edit_2,
          },
          ...allMap.entries.map((e) => {
                'type': (e.value['isCustom'] == true) ? 'shortcut' : 'category',
                'key': e.key,
                'label': e.value['label'] as String,
                'icon': e.value['icon'] as IconData,
              }),
          // issue #83: The connection saved in the Remote sidebar can directly occupy a bottom column slot.
          // Click to go directly to the connection (previously you could only select the general "Connections" tab containing them).
          ...NetworkConnectionsService.getConnections().map((conn) => {
                'type': 'remote',
                'key': conn.id,
                'label': conn.name,
                'icon': Broken.cloud,
              }),
        ];
        final currentType = current?['type'];
        final currentKey = current?['key'];
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 12),
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.grey.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 16),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Text(
                  l10n.ui_pick_bottom_tab,
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Text(
                  l10n.ui_bottom_tab_slot(slot + 1),
                  style: TextStyle(
                    fontSize: 12,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Flexible(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    // Two-column layout: vertical dividing line in the middle to prevent a single column from being too long and requiring scrolling.
                    // At the end are two gray action items: "Restore Default" (only appears when configured) and
                    // "Close" (hide the slot, the tab is no longer displayed in the bottom navigation bar; the original configuration is retained,
                    // Re-select the page to restore the display).
                    final all = [
                      ...options,
                      if (current != null)
                        {
                          'type': 'reset',
                          'key': '',
                          'label': l10n.ui_restore_default,
                          'icon': Broken.refresh,
                          'isReset': true,
                        },
                      {
                        'type': 'disabled',
                        'key': '',
                        'label': l10n.ui_close,
                        'icon': Broken.close_circle,
                        'isDisable': true,
                      },
                    ];
                    final half = (all.length / 2).ceil();
                    final left = all.sublist(0, half);
                    final right = all.sublist(half);
                    Widget buildCell(Map<String, dynamic> opt) {
                      final isReset = opt['isReset'] == true;
                      final isDisable = opt['isDisable'] == true;
                      // "Close" and "Restore to Default" are both action items, but the colors distinguish semantics:
                      // Off = red (dangerous action), restore to default = yellow (warning/reset).
                      final isAction = isReset || isDisable;
                      final Color actionColor = isDisable
                          ? theme.colorScheme.error
                          : Colors.orange.shade600;
                      // In the selected state of "Close", see the slot enable switch (tick it when it is closed).
                      // The remaining items depend on the current page configuration.
                      final selected = isDisable
                          ? !PreferencesService.getBottomTabSlotEnabled(slot)
                          : !isReset &&
                              currentType == opt['type'] &&
                              currentKey == opt['key'];
                      return InkWell(
                        onTap: () => Navigator.pop(sheetContext, {
                          'type': opt['type'] as String,
                          'key': opt['key'] as String,
                        }),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          child: Row(
                            children: [
                              Icon(
                                opt['icon'] as IconData,
                                size: 20,
                                color: isAction
                                    ? actionColor
                                    : theme.colorScheme.primary,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  opt['label'] as String,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: isAction
                                      ? TextStyle(color: actionColor)
                                      : null,
                                ),
                              ),
                              if (selected)
                                Icon(
                                  Broken.check,
                                  size: 18,
                                  color: theme.colorScheme.primary,
                                ),
                            ],
                          ),
                        ),
                      );
                    }

                    Widget buildCol(List<Map<String, dynamic>> cells) {
                      return ListView(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        children: [for (final c in cells) buildCell(c)],
                      );
                    }

                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(child: buildCol(left)),
                        Container(
                          width: 1,
                          color: theme.colorScheme.outlineVariant
                              .withValues(alpha: 0.3),
                        ),
                        Expanded(child: buildCol(right)),
                      ],
                    );
                  },
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  @override
  State<QuickCategoriesGrid> createState() => _QuickCategoriesGridState();
}

class _QuickCategoriesGridState extends State<QuickCategoriesGrid> {
  // Drag and drop sort status
  bool _isDragging = false;
  int _draggingIndex = -1;
  int _targetIndex = -1;
  Offset _dragOffset = Offset.zero;
  OverlayEntry? _overlayEntry;
  OverlayEntry? _menuOverlayEntry;
  final GlobalKey _gridKey = GlobalKey();

  /// GlobalKey of each category card icon (InkWell), **reused by category id**.
  ///
  /// ## Why must it be reused (2026-11-28 critical fix)
  ///
  /// The original implementation writes `final iconKey = GlobalKey();` in itemBuilder - **Create a
  /// new one** for each build, and treat it as `InkWell`'s `key`: ```dart child: InkWell(key:
  /// iconKey, onTap: () {... }) ```
  ///
  /// Flutter's matching rules are: **key changed ⇒ old Element cannot match ⇒ destroyed and
  /// rebuilt**. So every rebuild will dispose the `InkWell` of **all** cards together with the
  /// `RawGestureDetector` inside it.
  ///
  /// The consequences are fatal: ** Gestures falling within the "press-lift" window are disposed ⇒
  /// `onTap` are never triggered ⇒ users see "no response when clicked"**; even the ripple/bump
  /// animation of the press will be erased (corresponding to the "no press feedback at all"
  /// measured by the user).
  ///
  /// And this grid is `context.watch<MediaProvider>()` ⇒ **MediaProvider will rebuild the entire
  /// grid every time notifyListeners**. In the real machine log, notifications continued during the
  /// media scan, so "the click landed in the notification window and was swallowed" - the user
  /// failed to click A, succeeded to click B, and failed to click C, showing an **alternate
  /// effect** (whoever landed in the notification window and who failed has nothing to do with the
  /// button itself).
  ///
  /// After reusing the same key: Element is retained during reconstruction ⇒ **Gestures on the fly
  /// are no longer canceled**. By the way, "`iconKey.currentContext` becomes null after
  /// reconstruction ⇒ Navigation animation degrades to direct push without animation" (2026-11-28
  /// Round 15: The entry and exit animation of the category page has been completely removed. This
  /// key is now only used to ensure the stability of the Element identity of `InkWell`).
  ///
  /// The same file `_CustomizeCategoriesSheetState._getItemKey` (:2213) has already been written in
  /// this correct way, and it is aligned here.
  final Map<String, GlobalKey> _cardKeys = <String, GlobalKey>{};

  GlobalKey _getCardKey(String labelKey) {
    return _cardKeys.putIfAbsent(labelKey, () => GlobalKey());
  }
  // Long press menu→drag to switch
  Offset? _longPressOrigin;

  /// Enter the category page (**No entry and exit animation**).
  ///
  /// ## Why remove the expand/collapse animation (2026-11-28 Round 15, explicitly requested by the
  /// user)
  ///
  /// The original implementation is [_RadialExpandRoute] + [_RadialTransition] that "spreads in
  /// from the center of the icon": stack a layer of colored mist when entering, and close it again
  /// when exiting. When the user checked "no response when clicking/no feedback when long pressing"
  /// on Huawei Enjoy E20, he suspected that it was related to animation, and made it clear **"It
  /// doesn't matter even if it is not related to animation. There is no need to retain the
  /// animation effect at present"**.
  ///
  /// In addition to the look and feel, this animation has real costs on this machine:
  ///
  /// * During the transition, each frame must be synthesized into a full layer of full screen `ColoredBox` (`Stack` + `RepaintBoundary`),
  /// The single-frame raster of this machine can reach 300ms+ ⇒ It will only be easier to drop frames during animation.
  /// Occupy UI isolate longer ⇒ Touch events are queued and waiting ⇒ Subjectively "no response when clicked";
  /// * During the transition, the routing is still in the transition state of `Navigator`, and the hit test is the same as `ModalBarrier`
  /// The behavior is different from the static state, and it is easy to get mixed up with the gesture arena.
  ///
  /// ⇒ Now changed to **zero duration** routing push: no entry and exit animation, no full screen color mask
  /// Participate in synthesis. The navigation itself (in-shell push, retaining the bottom bar) is completely unchanged.
  void _navigateToCategory({required Widget targetPage}) {
    // Navigation within the shell: Category page (pictures/videos/audio/documents/downloads/screenshots/compressed packages/installation packages/recent...)
    // The bottom 4-tab remains visible after entering.
    ShellNavigator.push(
      context,
      PageRouteBuilder<void>(
        // Zero duration ⇒ No transition animation is played (shows when entering, disappears when exiting).
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        pageBuilder: (_, __, ___) => targetPage,
      ),
    );
  }

  /// Start drag sorting
  void _startDrag(
    int index,
    Offset localPosition,
    Widget dragWidget,
    Color color,
  ) {
    _isDragging = true;
    _draggingIndex = index;
    _targetIndex = index;
    _dragOffset = localPosition;

    _overlayEntry = OverlayEntry(
      builder: (context) => Positioned(
        left: _dragOffset.dx - 32,
        top: _dragOffset.dy - 32,
        child: Material(
          elevation: 6,
          borderRadius: BorderRadius.circular(8),
          color: color.withValues(alpha: 0.3),
          child: Container(
            width: 64,
            height: 64,
            alignment: Alignment.center,
            child: dragWidget,
          ),
        ),
      ),
    );
    Overlay.of(context).insert(_overlayEntry!);
    setState(() {});
  }

  /// Update drag position
  void _updateDrag(Offset globalPosition) {
    _dragOffset = globalPosition;
    _overlayEntry?.markNeedsBuild();

    final gridRenderBox =
        _gridKey.currentContext?.findRenderObject() as RenderBox?;
    if (gridRenderBox == null) return;

    final localPosition = gridRenderBox.globalToLocal(globalPosition);
    final screenWidth = gridRenderBox.size.width;
    // Share the same set of geometry with build (including large-screen adaptive column number and "row height anchoring pre-optimization baseline"
    // Logic): Once the two formulas are out of sync, the drag sorting will go wrong.
    final columns = _effectiveGridColumns(
      PreferencesService.getCategoriesGridColumns(),
      screenWidth,
    );
    final metrics = _gridMetrics(screenWidth, columns);
    final itemWidth = metrics.itemWidth;
    final itemHeight = metrics.rowHeight;

    double colFraction =
        localPosition.dx / (itemWidth + _kCategoryGridSpacing);
    double rowFraction =
        localPosition.dy / (itemHeight + _kCategoryGridSpacing);

    int adjustedCol = colFraction.round();
    int adjustedRow = rowFraction.round();

    int newIndex = adjustedRow * columns + adjustedCol;

    final visible = _visibleOrderOf(
      PreferencesService.resolveFullOrder(
        context.read<MediaProvider>().categoryOrder,
      ),
    );

    if (newIndex >= 0 && newIndex != _targetIndex) {
      // Unified model: The grid displays the visible sequence of "category + system entrance".
      // The drag target is limited to the visible sequence (0..len-1).
      _targetIndex = newIndex.clamp(0, visible.length - 1);
      setState(() {});
    }
  }

  /// End drag sorting: visible sequence rearrangement → merge back to complete order → double write
  /// (full_grid_order authoritative, categoryOrder synchronized classification part)
  void _endDrag() {
    _overlayEntry?.remove();
    _overlayEntry = null;

    if (_isDragging &&
        _draggingIndex != _targetIndex &&
        _targetIndex >= 0) {
      final mediaProvider = context.read<MediaProvider>();
      final fullOrder =
          PreferencesService.resolveFullOrder(mediaProvider.categoryOrder);
      final visible = _visibleOrderOf(fullOrder);
      if (_draggingIndex >= 0 &&
          _draggingIndex < visible.length &&
          _targetIndex <= visible.length) {
        final newVisible = [...visible];
        final item = newVisible.removeAt(_draggingIndex);
        newVisible.insert(_targetIndex.clamp(0, newVisible.length), item);
        final merged = _mergeVisibleIntoFull(fullOrder, newVisible);
        PreferencesService.saveFullGridOrder(merged);
        final newCatOrder = merged
            .where((e) => !PreferencesService.isSysEntryKey(e))
            .toList();
        if (!_sameList(newCatOrder, mediaProvider.categoryOrder)) {
          mediaProvider.setCategoryOrder(newCatOrder);
        }
      }
    }

    _isDragging = false;
    _draggingIndex = -1;
    _targetIndex = -1;
    setState(() {});
  }

  /// Parse the visible order of category pages from the complete order (filtering inactive
  /// categories and hiding system entries).
  List<String> _visibleOrderOf(List<String> fullOrder) {
    final mediaProvider = context.read<MediaProvider>();
    final allCategoriesMap = QuickCategoriesGrid.getAllCategoriesMap(
      context,
      Theme.of(context).brightness == Brightness.dark,
      widget.onNavigateTab,
    );
    return fullOrder
        .where((k) {
          if (k == PreferencesService.sysCustomKey) {
            return PreferencesService.getCustomEntryVisible();
          }
          if (k == PreferencesService.sysTransfersKey) {
            return PreferencesService.getTransfersEntryVisible();
          }
          if (k == PreferencesService.sysSettingsKey) {
            return PreferencesService.getSettingsEntryVisible();
          }
          return mediaProvider.activeCategories.contains(k) &&
              allCategoriesMap.containsKey(k);
        })
        .toList();
  }

  /// The visible sequence is rearranged and merged back into the complete order: hidden items
  /// maintain their original relative positions, and visible items are in the new order.
  List<String> _mergeVisibleIntoFull(
    List<String> fullOrder,
    List<String> newVisible,
  ) {
    final visibleSet = newVisible.toSet();
    final hidden =
        fullOrder.where((e) => !visibleSet.contains(e)).toList();
    final result = <String>[];
    String? prev;
    var hi = 0;
    for (final v in newVisible) {
      if (prev != null) {
        final vIdx = fullOrder.indexOf(v);
        final pIdx = fullOrder.indexOf(prev);
        while (hi < hidden.length) {
          final hIdx = fullOrder.indexOf(hidden[hi]);
          if (hIdx > pIdx && hIdx < vIdx) {
            result.add(hidden[hi]);
            hi++;
          } else {
            break;
          }
        }
      }
      result.add(v);
      prev = v;
    }
    result.addAll(hidden.sublist(hi));
    return result;
  }

  bool _sameList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Long press the category icon to pop up the context menu (similar to the effect of long press
  /// on the Android desktop icon). Use Listener instead of GestureDetector to avoid dragging
  /// gestures being cut off.
  // Note: This method is 100% replica of the v1.1.32 historical version (the user confirms that a long press will display the menu).
  // Subsequent "left alignment" optimization (iconKey positioning/menuTop flipping, etc.) once caused the menu to disappear/the background to be transparent
  // After a series of regression issues have been rolled back, please do not change this structure again.
  void _showCategoryContextMenu({
    required Offset position,
    required String labelKey,
    required Color color,
  }) {
    _closeMenuOverlay();
    final mediaProvider = context.read<MediaProvider>();
    final isEnabled = mediaProvider.activeCategories.contains(labelKey);
    final l10n = L10n.of(context);
    final theme = Theme.of(context);

    // Menu positioning: Align to the left, no overflow is allowed based on icon position
    final screenWidth = MediaQuery.sizeOf(context).width;
    const menuMinWidth = 180.0;
    const edgeMargin = 16.0;
    // The left edge of the menu is aligned with the left edge of the icon (icon width 64, center ~32)
    final double menuLeft =
        (position.dx - 32).clamp(edgeMargin, screenWidth - menuMinWidth - edgeMargin);

    _menuOverlayEntry = OverlayEntry(
      builder: (overlayCtx) {
        return _CategoryMenuOverlayWidget(
          menuLeft: menuLeft,
          menuTop: position.dy,
          labelKey: labelKey,
          color: color,
          isEnabled: isEnabled,
          theme: theme,
          l10n: l10n,
          getCategoryIndex: () => _getVisibleIndex(labelKey),
          getCategoryIcon: () => _getCategoryIcon(labelKey),
          onDragStart: (dragPos) {
            _startDrag(
              _getVisibleIndex(labelKey),
              dragPos,
              Icon(_getCategoryIcon(labelKey), color: color, size: 28),
              color,
            );
          },
          onDragUpdate: (pos) => _updateDrag(pos),
          onDragEnd: () {
            _endDrag();
            _closeMenuOverlay();
          },
          onDismiss: _closeMenuOverlay,
          onMenuAction: (action) {
            _closeMenuOverlay();
            _handleMenuAction(action, labelKey);
          },
          buildMenuItem: (icon, label, colorParam, onTap) =>
              _buildMenuItem(icon: icon, label: label, color: colorParam, onTap: onTap),
        );
      },
    );

    Overlay.of(context).insert(_menuOverlayEntry!);
  }

  void _closeMenuOverlay() {
    _menuOverlayEntry?.remove();
    _menuOverlayEntry = null;
  }

  /// System entrance card long press menu (Customize/Transfer/Settings, reuse the Overlay menu
  /// structure of the category card).
  void _showSystemEntryMenu({
    required Offset position,
    required String entryKey,
    required Color color,
  }) {
    _closeMenuOverlay();
    final bool isEnabled;
    final IconData menuIcon;
    if (entryKey == PreferencesService.sysCustomKey) {
      isEnabled = PreferencesService.getCustomEntryVisible();
      menuIcon = Broken.edit_2;
    } else if (entryKey == PreferencesService.sysTransfersKey) {
      isEnabled = PreferencesService.getTransfersEntryVisible();
      menuIcon = Broken.link;
    } else {
      isEnabled = PreferencesService.getSettingsEntryVisible();
      menuIcon = Broken.setting_2;
    }
    // The three system entry cards (Customize/Transfer/Settings) all display the "Custom Shortcut" menu item.
    // Consistent with category cards - in the early days, only the "Customize" entry was available, and the menu would have one less item after long-pressing Transfer/Settings.
    const showCustomizeItem = true;
    final l10n = L10n.of(context);
    final theme = Theme.of(context);

    final screenWidth = MediaQuery.sizeOf(context).width;
    const menuMinWidth = 180.0;
    const edgeMargin = 16.0;
    final menuLeft =
        (position.dx - 32).clamp(edgeMargin, screenWidth - menuMinWidth - edgeMargin);

    _menuOverlayEntry = OverlayEntry(
      builder: (overlayCtx) {
        return _CategoryMenuOverlayWidget(
          menuLeft: menuLeft,
          menuTop: position.dy,
          labelKey: entryKey,
          color: color,
          isEnabled: isEnabled,
          theme: theme,
          l10n: l10n,
          showCustomizeItem: showCustomizeItem,
          getCategoryIndex: () => _getVisibleIndex(entryKey),
          getCategoryIcon: () => menuIcon,
          onDragStart: (dragPos) {
            _startDrag(
              _getVisibleIndex(entryKey),
              dragPos,
              Icon(menuIcon, color: color, size: 28),
              color,
            );
          },
          onDragUpdate: (pos) => _updateDrag(pos),
          onDragEnd: () {
            _endDrag();
            _closeMenuOverlay();
          },
          onDismiss: _closeMenuOverlay,
          onMenuAction: (action) {
            _closeMenuOverlay();
            switch (action) {
              case 'rename':
                _showRenameDialogForSysEntry(context, entryKey);
              case 'toggle':
                if (entryKey == PreferencesService.sysCustomKey) {
                  PreferencesService.saveCustomEntryVisible(
                    !PreferencesService.getCustomEntryVisible(),
                  );
                } else if (entryKey == PreferencesService.sysTransfersKey) {
                  PreferencesService.saveTransfersEntryVisible(
                    !PreferencesService.getTransfersEntryVisible(),
                  );
                } else {
                  PreferencesService.saveSettingsEntryVisible(
                    !PreferencesService.getSettingsEntryVisible(),
                  );
                }
              case 'customize':
                QuickCategoriesGrid.showCustomizeDialog(
                  context,
                  widget.onNavigateTab,
                );
            }
            setState(() {});
          },
          buildMenuItem: (icon, label, colorParam, onTap) =>
              _buildMenuItem(icon: icon, label: label, color: colorParam, onTap: onTap),
        );
      },
    );
    Overlay.of(context).insert(_menuOverlayEntry!);
  }

  /// Rename the system entrance display name in the grid (the same as the dialog in the
  /// configuration area).
  Future<void> _showRenameDialogForSysEntry(
    BuildContext context,
    String entryKey,
  ) async {
    final theme = Theme.of(context);
    final String initial;
    final String fallback;
    if (entryKey == PreferencesService.sysCustomKey) {
      fallback = L10n.of(context).ui_show_custom_entry;
      initial = PreferencesService.getCustomEntryLabel() ?? fallback;
    } else if (entryKey == PreferencesService.sysTransfersKey) {
      fallback = L10n.of(context).ui_transfers;
      initial = PreferencesService.getTransfersEntryLabel() ?? fallback;
    } else {
      fallback = L10n.of(context).cat_settings;
      initial = PreferencesService.getSettingsEntryLabel() ?? fallback;
    }
    final controller = TextEditingController(text: initial);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: theme.scaffoldBackgroundColor,
          title: Text(
            L10n.of(dialogContext).msgc8ce4b36,
            style: theme.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: InputDecoration(
              hintText: L10n.of(dialogContext).msgf139c5cf,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.1),
                ),
              ),
            ),
            onSubmitted: (_) => Navigator.of(dialogContext).pop(),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(L10n.of(dialogContext).ui_cancel),
            ),
            TextButton(
              onPressed: () {
                final newLabel = controller.text.trim();
                if (newLabel.isNotEmpty) {
                  if (entryKey == PreferencesService.sysCustomKey) {
                    PreferencesService.saveCustomEntryLabel(newLabel);
                  } else if (entryKey ==
                      PreferencesService.sysTransfersKey) {
                    PreferencesService.saveTransfersEntryLabel(newLabel);
                  } else {
                    PreferencesService.saveSettingsEntryLabel(newLabel);
                  }
                }
                Navigator.of(dialogContext).pop();
                if (mounted) setState(() {});
              },
              child: Text(
                L10n.of(dialogContext).ui_done,
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: theme.colorScheme.primary,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// Get the subscript of key in the "visible sequence".
  ///
  /// The grid displays the visible sequence "Category + System Entry
  /// (Customize/Transfer/Settings)", and the index used for drag-and-drop sorting (`_startDrag` /
  /// `_draggingIndex` / `_targetIndex` / `_mergeVisibleIntoFull`) **all uses it as the coordinate
  /// system**, so the subscript must also go to `_visibleOrderOf`. In the early days, a
  /// "category-only" list was used here. As long as the system entry was dragged in front of the
  /// category, the subscripts would be misaligned as a whole.
  int _getVisibleIndex(String key) {
    final mediaProvider = context.read<MediaProvider>();
    return _visibleOrderOf(
      PreferencesService.resolveFullOrder(mediaProvider.categoryOrder),
    ).indexOf(key);
  }

  IconData _getCategoryIcon(String labelKey) {
    final allCategoriesMap = QuickCategoriesGrid.getAllCategoriesMap(
      context,
      Theme.of(context).brightness == Brightness.dark,
      widget.onNavigateTab,
    );
    final cat = allCategoriesMap[labelKey];
    if (cat == null) return Icons.folder;
    return cat['icon'] as IconData;
  }

  Widget _buildMenuItem({
    required IconData icon,
    required String label,
    required Color color,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      child: Container(
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        alignment: Alignment.centerLeft,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(
              width: 24,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Icon(icon, size: 20, color: color),
              ),
            ),
            const SizedBox(width: 12),
            Text(
              label,
              style: const TextStyle(fontSize: 14),
              textAlign: TextAlign.start,
            ),
          ],
        ),
      ),
    );
  }

  void _handleMenuAction(String action, String labelKey) {
    switch (action) {
      case 'rename':
        _showRenameDialogForGrid(labelKey);
      case 'customize':
        QuickCategoriesGrid.showCustomizeDialog(context, widget.onNavigateTab);
      case 'toggle':
        context.read<MediaProvider>().toggleCategory(labelKey);
    }
  }

  Future<void> _showRenameDialogForGrid(String labelKey) async {
    final allCategoriesMap = QuickCategoriesGrid.getAllCategoriesMap(
      context,
      Theme.of(context).brightness == Brightness.dark,
      widget.onNavigateTab,
    );
    final cat = allCategoriesMap[labelKey];
    if (cat == null) return;
    final currentLabel = cat['label'] as String;
    final theme = Theme.of(context);
    final TextEditingController controller = TextEditingController(
      text: currentLabel,
    );

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: theme.scaffoldBackgroundColor,
          title: Text(
            L10n.of(context).msgc8ce4b36,
            style: theme.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: InputDecoration(
              hintText: L10n.of(context).msgf139c5cf,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.1),
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(L10n.of(context).ui_cancel),
            ),
            TextButton(
              onPressed: () {
                final newLabel = controller.text.trim();
                if (newLabel.isNotEmpty) {
                  context.read<MediaProvider>().renameCategory(
                    labelKey,
                    newLabel,
                  );
                }
                Navigator.of(ctx).pop();
              },
              child: Text(
                L10n.of(context).ui_done,
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: theme.colorScheme.primary,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    // Diagnostic Count (2026-11-27): See services/build_trigger_counter.dart.
    BuildTriggerCounter.categoryGridBuilds++;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final mediaProvider = context.watch<MediaProvider>();
    // Card style (0=bottom + border / 1=minimalist / 2=list). Use select to subscribe to only this field.
    // Avoid FileManagerProvider's high-frequency notify (directory refresh, etc.) and rebuild the entire grid.
    final cardStyle = context.select<FileManagerProvider, int>(
      (p) => p.categoryCardStyle,
    );

    final allCategoriesMap = QuickCategoriesGrid.getAllCategoriesMap(
      context,
      isDark,
      widget.onNavigateTab,
    );

    // Unify the complete order (full_grid_order: classification + system entry chain),
    // Category page grid showing its filtered view (activated category + visible system entry),
    // Any drag and drop between the configuration area and the grid will be synchronized in both directions.
    final fullOrder =
        PreferencesService.resolveFullOrder(mediaProvider.categoryOrder);
    final visibleOrder = _visibleOrderOf(fullOrder);
    final itemCount = visibleOrder.length;

    // Left and right margins 8 (original 16): original outer margin 16, leaving nearly half the width of a card on both sides of the screen when there are 2 columns.
    // The look and feel is "squeezed in the middle and scattered on both sides", so it is narrowed to 8, so that the overall grid expands and the cards become wider.
    // ⚠️ Pay attention to the matching constraints: the card spacing remains 2 (the same as before optimization), and the row height is **anchored to the pre-optimization
    // Design value** (see legacyItemW / rowHeight below) ⇒ Margin narrowing only affects width and does not increase verticality
    // Occupy, the number of rows that can be displayed on one screen is exactly the same as before optimization (otherwise the last row will be squeezed out of the screen when there are 3 columns).
    // The title row is also within this Padding, so "Quick Category/Custom" is still aligned with the left edge of the grid.
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.showTitle)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  L10n.of(context).cat_quick_categories,
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.bold,
                    fontSize: 18,
                  ),
                ),
                InkWell(
                  onTap: () => QuickCategoriesGrid.showCustomizeDialog(
                    context,
                    widget.onNavigateTab,
                  ),
                  borderRadius: BorderRadius.circular(16),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8.0,
                      vertical: 4.0,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Broken.edit_2,
                          size: 16,
                          color: theme.colorScheme.primary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          L10n.of(context).msgf1d4ff50,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            )
          else
            const SizedBox.shrink(),
          if (visibleOrder.isEmpty)
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 24.0),
                child: Text(
                  L10n.of(context).msg490ac572,
                  style: TextStyle(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                  ),
                ),
              ),
            )
          else if (cardStyle == 2)
            // "List" style: Vertical single column row, bypassing the grid and drag-and-drop sorting links.
            _buildCategoryList(theme, allCategoriesMap, visibleOrder)
          else
            Listener(
              onPointerMove: _isDragging
                  ? (event) => _updateDrag(event.position)
                  : null,
              onPointerUp: _isDragging ? (event) => _endDrag() : null,
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 300),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    // Spacing and geometric unity are derived by _gridMetrics (same origin as _updateDrag,
                    // To avoid the drift of two formulas causing dragging to the wrong row).
                    const spacing = _kCategoryGridSpacing;
                    // Large screen (tablet/landscape/e-ink display) adaptive column number: maximum expectation according to card
                    // The width is automatically added to the column to prevent the icon from being enlarged proportionally with the card (issue #76).
                    // If the width on the phone is < threshold, the number of columns selected by the user will take effect as it is.
                    final columns = _effectiveGridColumns(
                      PreferencesService.getCategoriesGridColumns(),
                      constraints.maxWidth,
                    );
                    final metrics = _gridMetrics(constraints.maxWidth, columns);
                    final rowHeight = metrics.rowHeight;
                    // The icon is scaled proportionally to the width of the card: the ratio of the icon to the card remains the same as before optimization.
                    // When the card becomes wider, the icon will increase slightly simultaneously and will not appear empty in the card.
                    final iconSize =
                        metrics.itemWidth *
                        (columns == 4 ? 0.46 : (columns == 3 ? 0.40 : 0.30));
                    final grid = RepaintBoundary(
                      // ⚠️ RepaintBoundary (2026-11-27 performance fix):
                      // Each card in the category grid carries a `BoxShadow(blurRadius: 8)` (GPU Gaussian
                      // Blur) + Gradient + Stroke. It turns out that there is no RepaintBoundary in the entire database.
                      // So as soon as other controls are redrawn, these blurs have to be redone in batches.
                      // After applying the border, the grid itself remains unchanged and the rasterized layer is reused.
                      child: GridView.builder(
                  key: _gridKey,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  // ⚠️ Here** must be explicitly given to padding (even if it is zero), and must not be left to the default null**:
                  // `ScrollView` (same origin as GridView/ListView) will automatically
                  // Put the **vertical component** of `MediaQuery.padding` (= status bar height, native 28dp)
                  // Added to the beginning and end as SliverPadding - see flutter source code
                  // `widgets/scroll_view.dart:900-930`（"Automatically pad sliver with
                  // padding from MediaQuery"). Phenomenon: A large section appears out of thin air between the card and the search bar.
                  // White space (28dp), and pulling it up can push it up - because it is white space in the content,
                  // Not a layout offset. The top breathing space is unified by the outer layer
                  // Provided by SingleChildScrollView of `home_screen._buildHomeTab`.
                  padding: EdgeInsets.zero,
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    crossAxisSpacing: spacing,
                    mainAxisSpacing: spacing,
                    // The row height is determined by mainAxisExtent (replacing childAspectRatio): the width depends on the margin
                    // Narrow and grow, highly anchored to the design value before optimization, and the two are decoupled.
                    mainAxisExtent: rowHeight,
                  ),
                  itemCount: itemCount,
                  itemBuilder: (context, index) {
                    final key = visibleOrder[index];
                    // System entry card (customization/transfer/setting): consistent with the classification card,
                    // Supports long press menu (rename/display switch) and long press drag sorting.
                    if (PreferencesService.isSysEntryKey(key)) {
                      return _buildSysEntryCard(
                        theme,
                        iconSize,
                        key,
                        index,
                        cardStyle,
                      );
                    }
                    final cat = allCategoriesMap[key];
                    if (cat == null) {
                      return const SizedBox.shrink(key: ValueKey('empty2'));
                    }
                    final labelKey = key;
                    final label = cat['label'] as String;
                    final icon = cat['icon'] as IconData;
                    final color = cat['color'] as Color;
                    final iconColor = (cat['iconColor'] ?? color) as Color;
                    final count = cat['count'] as String;
                    final pageBuilder =
                        cat['pageBuilder'] as Widget Function()?;
                    final action = cat['action'] as VoidCallback?;
                    final showLabels =
                        PreferencesService.getShowCategoryLabels();
                    // ⚠️ **Reuse** GlobalKey by category id (see the comments of _getCardKey):
                    // Each time a new GlobalKey is created in a build, the Element of InkWell will be destroyed and rebuilt.
                    // Thus dispose the flying gesture ⇒ onTap is never triggered ⇒ "No response when clicked".
                    final iconKey = _getCardKey(labelKey);

                    final isBeingDragged =
                        _isDragging && _draggingIndex == index;
                    final isTarget =
                        _isDragging &&
                        _targetIndex == index &&
                        _draggingIndex != index;

                    // Reliable solution consistent with breadcrumbs: when long pressing a category icon to start an interaction (long press menu or drag sorting)
                    // Set categoryReorderInteracting so that the left and right sliding page switching detection of home is suppressed during this gesture.
                    // Avoid long press and drag sorting from being misjudged as switching category pages/quick operation pages. Note: This bit is only set when "long press" starts.
                    // Ordinary fast horizontal swiping (without triggering a long press) can still cut pages normally.
                    final fm = context.read<FileManagerProvider>();
                    // It bulges slightly when pressed (same set of spring physics as the bottom bar), and rebounds when released.
                    // When long pressing and dragging to sort, the pointer displacement is >12dp, LiquidPressable will automatically cancel the press.
                    // Will not fight with the drag feedback of "original card fades out + ghost follows hand".
                    return LiquidPressable(
                      pressScale: 1.035,
                      child: GestureDetector(
                      // ⚠️ Explicit opaque (2026-11-28 Round 14).
                      //
                      // Under the default deferToChild semantics, this recognizer is only hit if the child is hit first.
                      // Only then does it enter the hit path. There are several "white spaces" in the category cards (card margins,
                      // The area outside the transparent border of the decorative layer) once the child misses,
                      // If you press and hold the recognizer, it is **not in the hit path at all** ⇒ You will never receive events if you press and hold it for a long time.
                      // opaque makes the entire card (including padding) count as a hit.
                      // Guaranteed long press recognizer is 100% in path.
                      behavior: HitTestBehavior.opaque,
                      onLongPressDown: (_) {
                        // ⚠️ Decisive evidence collection (14th round on 2026-11-28).
                        //
                        // `onLongPressDown` At the moment when the **long press recognizer receives a pointer down**
                        // Trigger (framework source code `gestures/long_press.dart`
                        // → `handlePrimaryPointer` → `_checkLongPressDown`），
                        // It has nothing to do with dead lines, arenas, or slops.
                        //
                        // ⇒ Therefore, it can cut through two completely different types of faults:
                        // * There is this log, but there is no "long press menu grab gesture"
                        // ⇒ The identifier is in the hit path, the problem is in the dead line/arena/slop;
                        // * **There is no** this log
                        // ⇒ Your finger does not rest on the control with long press recognizer at all
                        // (Or the control is swapped out the moment it's pressed).
                        WebdavDebugLog.logAlways('[tap] Long press (category card) $label');
                      },
                      onLongPressStart: (details) {
                        // Evidence collection: The long press recognizer captures the gesture ⇒ The child tap will be rejected
                        // ⇒ What the user sees is “no response after clicking”. This log can directly identify
                        // "Snatched by long press" and "Cancelled by reconstruction".
                        WebdavDebugLog.logAlways('[tap] Long press menu grab gesture $label');
                        fm.setCategoryReorderInteracting(true);
                        _longPressOrigin = details.globalPosition;
                        _showCategoryContextMenu(
                          position: details.globalPosition,
                          labelKey: labelKey,
                          color: color,
                        );
                      },
                      onLongPressMoveUpdate: (details) {
                        if (_isDragging) {
                          _updateDrag(details.globalPosition);
                          return;
                        }
                        if (_menuOverlayEntry == null) return;
                        final origin = _longPressOrigin;
                        if (origin == null) return;
                        final distance =
                            (details.globalPosition - origin).distance;
                        if (distance > 10.0) {
                          _closeMenuOverlay();
                          _startDrag(
                            index,
                            details.globalPosition,
                            Icon(
                              _getCategoryIcon(labelKey),
                              color: color,
                              size: 28,
                            ),
                            color,
                          );
                        }
                      },
                      onLongPressEnd: (_) {
                        if (_isDragging) {
                          _endDrag();
                        }
                        fm.setCategoryReorderInteracting(false);
                        _longPressOrigin = null;
                      },
                      child: Opacity(
                        opacity: isBeingDragged ? 0.3 : (isTarget ? 0.6 : 1.0),
                        child: Container(
                          key: ValueKey(labelKey),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            // Minimalist mode (cardStyle==1) only removes the decorative layer: background color / border /
                            // Shadows are all invisible. But keep the 1px **transparent** border ——
                            // The border of BoxDecoration will participate in the calculation of content padding, directly
                            // Setting null will offset the position of the icon and text in the two modes.
                            color: cardStyle == 0
                                ? theme.colorScheme.primary.withValues(alpha: 0.05)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: cardStyle == 0
                                  ? theme.colorScheme.primary.withValues(alpha: 0.22)
                                  : Colors.transparent,
                              width: 1,
                            ),
                            boxShadow: cardStyle == 0
                                ? [
                                    BoxShadow(
                                      color: Colors.black.withValues(alpha: 0.06),
                                      blurRadius: 8,
                                      offset: const Offset(0, 2),
                                    ),
                                  ]
                                : const [],
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                            Material(
                              color: Colors.transparent,
                              child: InkWell(
                                key: iconKey,
                                onTap: () {
                                  // Evidence collection: Is this onTap **really executed**?
                                  // Aligned with the "Click #N" of the global probe, you can distinguish
                                  // "The gesture was swallowed (the callback did not run)" and "The callback ran but the effect did not come out."
                                  WebdavDebugLog.logAlways('[tap] Category card onTap $label');
                                  if (!_isDragging) {
                                    if (pageBuilder != null) {
                                      _navigateToCategory(
                                        targetPage: pageBuilder(),
                                      );
                                    } else {
                                      action?.call();
                                    }
                                  }
                                },
                                customBorder: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                splashColor: color.withValues(alpha: 0.25),
                                highlightColor: color.withValues(alpha: 0.15),
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(
                                      icon,
                                      color: iconColor,
                                      size: iconSize,
                                    ),
                                    if (showLabels) ...[
                                      const SizedBox(height: 4),
                                      Text(
                                        label,
                                        style: theme.textTheme.titleMedium
                                            ?.copyWith(
                                          fontWeight: FontWeight.w700,
                                          fontSize: 14,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      const SizedBox(height: 1),
                                    ],
                                    FittedBox(
                                      fit: BoxFit.scaleDown,
                                      alignment: Alignment.center,
                                      child: Text(
                                        count,
                                        style: theme.textTheme.bodySmall
                                            ?.copyWith(
                                          color: theme.textTheme.bodySmall
                                              ?.color
                                              ?.withValues(alpha: 0.7),
                                          fontSize: 11,
                                          fontWeight: FontWeight.w500,
                                          letterSpacing: -0.2,
                                          height: 1.1,
                                        ),
                                        maxLines: 1,
                                        textAlign: TextAlign.center,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                        ),
                      ),
                      ),
                    );
                  },
                    )
                            );
                    // Return directly: This component does not scroll internally (see the comments at the top of the class),
                    // Otherwise, the height of the visible area = the height of the content ⇒ will never scroll.
                    return grid;
                  },
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// "List" card style (cardStyle == 2): Categories and system entries are rendered as a vertical
  /// single column - icon + name on the left, item count on the right. The click behavior is
  /// exactly the same as that of the grid card (the page corresponding to the category entry, the
  /// tab corresponding to the system entrance jump), and long pressing still pops up the same
  /// context menu as the grid; but the drag and drop sorting of the grid is not started (the list
  /// row has no grid geometry, _updateDrag cannot hit the row, and the sorting can be completed in
  /// the grid style or the "Custom Shortcut" dialog box).
  Widget _buildCategoryList(
    ThemeData theme,
    Map<String, Map<String, dynamic>> allCategoriesMap,
    List<String> visibleOrder,
  ) {
    final fm = context.read<FileManagerProvider>();
    final rows = <Widget>[];
    for (int i = 0; i < visibleOrder.length; i++) {
      final key = visibleOrder[i];
      // Line Separator: Indented from the right side of the icon, visually aligned with the icon column.
      if (rows.isNotEmpty) {
        rows.add(Divider(
          height: 1,
          thickness: 0.6,
          indent: 44,
          color: theme.dividerColor.withValues(alpha: 0.5),
        ));
      }

      final Widget row;
      if (PreferencesService.isSysEntryKey(key)) {
        // System Entry (Customize/Transport/Settings): Same origin as Grid's _buildSysEntryCard.
        final IconData icon;
        final String label;
        final VoidCallback onTap;
        if (key == PreferencesService.sysCustomKey) {
          icon = Broken.edit_2;
          label = PreferencesService.getCustomEntryLabel() ??
              L10n.of(context).msgf1d4ff50;
          onTap = () => QuickCategoriesGrid.showCustomizeDialog(
            context,
            widget.onNavigateTab,
          );
        } else if (key == PreferencesService.sysTransfersKey) {
          icon = Broken.link;
          label = PreferencesService.getTransfersEntryLabel() ??
              L10n.of(context).ui_transfers;
          onTap = () => widget.onNavigateTab.call(2);
        } else {
          icon = Broken.setting_2;
          label = PreferencesService.getSettingsEntryLabel() ??
              L10n.of(context).cat_settings;
          onTap = () => widget.onNavigateTab.call(3);
        }
        row = _buildListRow(
          theme,
          icon: icon,
          iconColor: theme.colorScheme.primary,
          label: label,
          count: null,
          onTap: onTap,
          onLongPressStart: (details) {
            fm.setCategoryReorderInteracting(true);
            _showSystemEntryMenu(
              position: details.globalPosition,
              entryKey: key,
              color: theme.colorScheme.primary,
            );
          },
          onLongPressEnd: (_) {
            fm.setCategoryReorderInteracting(false);
          },
        );
      } else {
        final cat = allCategoriesMap[key];
        if (cat == null) continue;
        final label = cat['label'] as String;
        final icon = cat['icon'] as IconData;
        final color = cat['color'] as Color;
        final iconColor = (cat['iconColor'] ?? color) as Color;
        final count = cat['count'] as String;
        final pageBuilder = cat['pageBuilder'] as Widget Function()?;
        final action = cat['action'] as VoidCallback?;
        // ⚠️ Icons under list style **no longer** require GlobalKey: the diffusion animation has been
        // 2026-11-28 The fifteenth round of removal (see the description of [_navigateToCategory]),
        // The icon position is only used as the center of the circle for the animation. Location information is no longer needed.
        row = _buildListRow(
          theme,
          icon: icon,
          iconColor: iconColor,
          label: label,
          count: count,
          onTap: () {
            if (pageBuilder != null) {
              _navigateToCategory(targetPage: pageBuilder());
            } else {
              action?.call();
            }
          },
          onLongPressStart: (details) {
            fm.setCategoryReorderInteracting(true);
            _showCategoryContextMenu(
              position: details.globalPosition,
              labelKey: key,
              color: color,
            );
          },
          onLongPressEnd: (_) {
            fm.setCategoryReorderInteracting(false);
          },
        );
      }
      rows.add(row);
    }
    return Column(children: rows);
  }

  /// Single line in list style: icon + name on left, count on right.
  /// [onLongPressStart]/[onLongPressEnd] The caller decides which menu to pop up; when the count is
  /// null (system entry), the text on the right is not displayed.
  Widget _buildListRow(
    ThemeData theme, {
    required IconData icon,
    required Color iconColor,
    required String label,
    required String? count,
    required VoidCallback onTap,
    required void Function(LongPressStartDetails) onLongPressStart,
    required void Function(LongPressEndDetails) onLongPressEnd,
  }) {
    return LiquidPressable(
      pressScale: 1.02,
      child: GestureDetector(
        // InkWell only has onLongPress, you need to distinguish start/end here (the long press menu is in
        // start pops up, end resets the reorder flag), so the outer layer uses GestureDetector to take over.
        // ⚠️opaque: Ensure that the entire line (including padding and margins) is in the hit path of the long press recognizer
        // (The principle is the same as the classification card, please see the notes at the classification card for details).
        behavior: HitTestBehavior.opaque,
        onLongPressDown: (_) {
          // Forensics: See comments on the classification card (onLongPressDown = recognizer received down).
          WebdavDebugLog.logAlways('[tap] Long press (list line) $label');
        },
        onLongPressStart: onLongPressStart,
        onLongPressEnd: onLongPressEnd,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: () {
              if (!_isDragging) onTap();
            },
            splashColor: iconColor.withValues(alpha: 0.12),
            highlightColor: iconColor.withValues(alpha: 0.08),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
              child: Row(
                children: [
                  Icon(icon, color: iconColor, size: 24),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      label,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (count != null && count.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Text(
                      count,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.textTheme.bodySmall?.color
                            ?.withValues(alpha: 0.6),
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The "Custom" entry card at the end of the category page grid: Click to open the custom
  /// shortcut dialog box. System entrance card (Customize/Transfer/Settings): Consistent with the
  /// category card, it supports long press menu (rename/display switch, customization also includes
  /// custom shortcuts) and long press drag sorting.
  Widget _buildSysEntryCard(
    ThemeData theme,
    double iconSize,
    String key,
    int index,
    int cardStyle,
  ) {
    final fm = context.read<FileManagerProvider>();
    final color = theme.colorScheme.primary;
    final IconData icon;
    final String label;
    final VoidCallback onTap;
    if (key == PreferencesService.sysCustomKey) {
      icon = Broken.edit_2;
      label = PreferencesService.getCustomEntryLabel() ??
          L10n.of(context).msgf1d4ff50;
      onTap = () => QuickCategoriesGrid.showCustomizeDialog(
        context,
        widget.onNavigateTab,
      );
    } else if (key == PreferencesService.sysTransfersKey) {
      icon = Broken.link;
      label = PreferencesService.getTransfersEntryLabel() ??
          L10n.of(context).ui_transfers;
      onTap = () => widget.onNavigateTab.call(2);
    } else {
      icon = Broken.setting_2;
      label = PreferencesService.getSettingsEntryLabel() ??
          L10n.of(context).cat_settings;
      onTap = () => widget.onNavigateTab.call(3);
    }
    // Consistent with sorting cards: gives translucent feedback when picked up/hit at target location.
    final isBeingDragged = _isDragging && _draggingIndex == index;
    final isTarget =
        _isDragging && _targetIndex == index && _draggingIndex != index;

    return LiquidPressable(
      pressScale: 1.035,
      child: GestureDetector(
      // ⚠️opaque: Same as the classification card, ensure that the long press recognizer must be in the hit path.
      behavior: HitTestBehavior.opaque,
      onLongPressDown: (_) {
        // Forensics: See comments on the classification card (onLongPressDown = recognizer received down).
        WebdavDebugLog.logAlways('[tap] Long press (system entry) $label');
      },
      onLongPressStart: (details) {
        fm.setCategoryReorderInteracting(true);
        _longPressOrigin = details.globalPosition;
        _showSystemEntryMenu(
          position: details.globalPosition,
          entryKey: key,
          color: color,
        );
      },
      onLongPressMoveUpdate: (details) {
        if (_isDragging) {
          _updateDrag(details.globalPosition);
          return;
        }
        if (_menuOverlayEntry == null) return;
        final origin = _longPressOrigin;
        if (origin == null) return;
        if ((details.globalPosition - origin).distance > 10.0) {
          _closeMenuOverlay();
          _startDrag(
            index,
            details.globalPosition,
            Icon(icon, color: color, size: 28),
            color,
          );
        }
      },
      onLongPressEnd: (_) {
        if (_isDragging) {
          _endDrag();
        }
        fm.setCategoryReorderInteracting(false);
        _longPressOrigin = null;
      },
      child: Opacity(
        opacity: isBeingDragged ? 0.3 : (isTarget ? 0.6 : 1.0),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
          decoration: BoxDecoration(
            // Consistently controlled by the "category card style" as the category card (the transparent border retains the placeholder,
            // Avoid content displacement between the two modes).
            color: cardStyle == 0
                ? theme.colorScheme.primary.withValues(alpha: 0.05)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: cardStyle == 0
                  ? theme.colorScheme.primary.withValues(alpha: 0.22)
                  : Colors.transparent,
              width: 1,
            ),
            boxShadow: cardStyle == 0
                ? [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.06),
                      blurRadius: 8,
                      offset: const Offset(0, 2),
                    ),
                  ]
                : const [],
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: onTap,
              splashColor: theme.colorScheme.primary.withValues(alpha: 0.25),
              highlightColor: theme.colorScheme.primary.withValues(alpha: 0.15),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, color: theme.colorScheme.primary, size: iconSize),
                  const SizedBox(height: 4),
                  Text(
                    label,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      fontSize: 14,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      ),
    );
  }
}

/// The Overlay component of the category long press dialog menu supports continuous gestures of
/// menu click and drag sorting. Use Listener (raw pointer events) instead of GestureDetector to
/// ensure that pointer events are not interrupted by overlay removal when dragging.
// Note: This component is 100% copied from the v1.1.32 historical version (the user confirms that a long press can display the menu and have a background).
// Subsequent optimizations (_pointerDownReceived protection/stretch alignment/explicit background color, etc.) have caused the menu to disappear/
// Background transparency, etc. have all been rolled back. Do not change this structure again.
class _CategoryMenuOverlayWidget extends StatefulWidget {
  final double menuLeft;
  final double menuTop;
  final String labelKey;
  final Color color;
  final bool isEnabled;
  final ThemeData theme;
  final dynamic l10n; // L10n type
  final int Function() getCategoryIndex;
  final IconData Function() getCategoryIcon;
  final void Function(Offset dragPos) onDragStart;
  final void Function(Offset pos) onDragUpdate;
  final VoidCallback onDragEnd;
  final VoidCallback onDismiss;
  final void Function(String action) onMenuAction;
  final Widget Function(IconData icon, String label, Color color, VoidCallback onTap) buildMenuItem;
  /// Whether to display the "Custom Shortcut" menu item (only displayed in the custom entrance)
  final bool showCustomizeItem;

  const _CategoryMenuOverlayWidget({
    required this.menuLeft,
    required this.menuTop,
    required this.labelKey,
    required this.color,
    required this.isEnabled,
    required this.theme,
    required this.l10n,
    required this.getCategoryIndex,
    required this.getCategoryIcon,
    required this.onDragStart,
    required this.onDragUpdate,
    required this.onDragEnd,
    required this.onDismiss,
    required this.onMenuAction,
    required this.buildMenuItem,
    this.showCustomizeItem = true,
  });

  @override
  State<_CategoryMenuOverlayWidget> createState() => _CategoryMenuOverlayWidgetState();
}

class _CategoryMenuOverlayWidgetState extends State<_CategoryMenuOverlayWidget> {
  bool _menuVisible = true;
  bool _dragActive = false;
  Offset _pointerDownPos = Offset.zero;

  static const double _dragThreshold = 8.0;

  void _onPointerDown(PointerDownEvent event) {
    _pointerDownPos = event.position;
    _dragActive = false;
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (!_dragActive) {
      final distance = (event.position - _pointerDownPos).distance;
      if (distance > _dragThreshold) {
        _dragActive = true;
        setState(() => _menuVisible = false);
        widget.onDragStart(event.position);
      }
    } else {
      widget.onDragUpdate(event.position);
    }
  }

  void _onPointerUp(PointerUpEvent event) {
    if (!_dragActive) {
      // Without dragging, it is regarded as clicking on the blank space to close the menu.
      widget.onDismiss();
    } else {
      widget.onDragEnd();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onPointerDown,
      onPointerMove: _onPointerMove,
      onPointerUp: _onPointerUp,
      child: Stack(
        children: [
          // Full screen transparent background, receiving pointer events
          Positioned.fill(child: Container(color: Colors.transparent)),
          // Menu content (hidden after dragging to activate)
          if (_menuVisible)
            Positioned(
              left: widget.menuLeft,
              top: widget.menuTop,
              child: Material(
                color: Colors.transparent,
                child: Container(
                  constraints: const BoxConstraints(minWidth: 180),
                  decoration: BoxDecoration(
                    color: widget.theme.cardColor,
                    borderRadius: BorderRadius.circular(12),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.2),
                        blurRadius: 8,
                        offset: const Offset(0, 4),
                      ),
                    ],
                  ),
child: IntrinsicWidth(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                      widget.buildMenuItem(
                        Icons.edit,
                        widget.l10n.msgc8ce4b36,
                        widget.color,
                        () => widget.onMenuAction('rename'),
                      ),
                      const Divider(height: 1),
                      widget.buildMenuItem(
                        widget.isEnabled ? Icons.visibility_off : Icons.visibility,
                        widget.isEnabled ? widget.l10n.ui_close_category : widget.l10n.ui_open_category,
                        widget.color,
                        () => widget.onMenuAction('toggle'),
                      ),
                      if (widget.showCustomizeItem) ...[
                        const Divider(height: 1),
                        widget.buildMenuItem(
                          Icons.shortcut,
                          widget.l10n.msge7d18d73,
                          widget.color,
                          () => widget.onMenuAction('customize'),
                        ),
                      ],
                    ],
                  ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _CustomizeCategoriesSheet extends StatefulWidget {
  final Function(int) onNavigateTab;
  final String? initialExpandLabelKey;

  const _CustomizeCategoriesSheet({
    required this.onNavigateTab,
    this.initialExpandLabelKey,
  });

  @override
  State<_CustomizeCategoriesSheet> createState() =>
      _CustomizeCategoriesSheetState();
}

class _CustomizeCategoriesSheetState extends State<_CustomizeCategoriesSheet> {
  final Map<String, GlobalKey> _itemKeys = {};
  bool _hasScrolledToTarget = false;

  GlobalKey _getItemKey(String label) {
    return _itemKeys.putIfAbsent(label, () => GlobalKey());
  }

  void _scrollToTargetItem(
    ScrollController scrollController,
    List<String> order,
  ) {
    if (_hasScrolledToTarget) return;
    final targetLabel = widget.initialExpandLabelKey;
    if (targetLabel == null) return;
    final targetIndex = order.indexOf(targetLabel);
    if (targetIndex < 0) return;

    final key = _itemKeys[targetLabel];
    if (key?.currentContext != null) {
      _hasScrolledToTarget = true;
      Scrollable.ensureVisible(
        key!.currentContext!,
        alignment: 0.4, // Scroll to near the middle of the screen
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeInOut,
      );
    } else {
      // The target item has not yet been rendered, estimate the position and scroll
      final estimatedOffset = targetIndex * 80.0;
      final maxScroll = scrollController.position.maxScrollExtent;
      final targetOffset = (estimatedOffset - 200).clamp(0.0, maxScroll);
      scrollController.animateTo(
        targetOffset,
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeInOut,
      );
      // Try precision scrolling again after delay
      Future.delayed(const Duration(milliseconds: 400), () {
        if (!mounted || _hasScrolledToTarget) return;
        final key2 = _itemKeys[targetLabel];
        if (key2 != null && key2.currentContext != null) {
          _hasScrolledToTarget = true;
          Scrollable.ensureVisible(
            key2.currentContext!,
            alignment: 0.4,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeInOut,
          );
        }
      });
    }
  }

  /// System entrance switch line (transmission/setting): consistent with the category item style,
  /// can be switched and renamed. Configuration area list item: System entrance
  /// (Customize/Transfer/Settings), consistent with the category item style, can be switched and
  /// renamed, and participates in drag sorting as an item of ReorderableListView.
  Widget _buildSysEntryListItem(
    BuildContext context,
    String key,
    StateSetter setModalState,
  ) {
    final theme = Theme.of(context);
    final IconData icon;
    final String label;
    final bool visible;
    if (key == PreferencesService.sysCustomKey) {
      icon = Broken.edit_2;
      label = PreferencesService.getCustomEntryLabel() ??
          L10n.of(context).ui_show_custom_entry;
      visible = PreferencesService.getCustomEntryVisible();
    } else if (key == PreferencesService.sysTransfersKey) {
      icon = Broken.link;
      label = PreferencesService.getTransfersEntryLabel() ??
          L10n.of(context).ui_transfers;
      visible = PreferencesService.getTransfersEntryVisible();
    } else {
      icon = Broken.setting_2;
      label = PreferencesService.getSettingsEntryLabel() ??
          L10n.of(context).cat_settings;
      visible = PreferencesService.getSettingsEntryVisible();
    }
    return Container(
      key: ValueKey(key),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // A layout that is completely isomorphic to the category item (CategoryItemWidget):
          // Do not set dense / do not cover contentPadding to ensure that the spacing between the title and the switch is consistent
          ListTile(
            leading: Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: theme.colorScheme.primary.withValues(alpha: 0.15),
                shape: BoxShape.rectangle,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Icon(icon, color: theme.colorScheme.primary, size: 22),
            ),
            title: Text(
              label,
              style: const TextStyle(
                fontWeight: FontWeight.w600,
                fontSize: 15,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  icon: const Icon(Icons.edit, color: Colors.grey, size: 20),
                  tooltip: L10n.of(context).msgc8ce4b36,
                  onPressed: () => _showSystemEntryRenameDialog(
                    context,
                    key,
                    setModalState,
                  ),
                ),
                const SizedBox(width: 4),
                Switch(
                  value: visible,
                  activeColor: theme.colorScheme.primary,
                  onChanged: (v) {
                    if (key == PreferencesService.sysCustomKey) {
                      PreferencesService.saveCustomEntryVisible(v);
                    } else if (key == PreferencesService.sysTransfersKey) {
                      PreferencesService.saveTransfersEntryVisible(v);
                    } else {
                      PreferencesService.saveSettingsEntryVisible(v);
                    }
                    setModalState(() {});
                    // Synchronously trigger category page grid reconstruction: after closing, the corresponding card is immediately hidden from the category page
                    context.read<MediaProvider>().notifyListeners();
                  },
                ),
                const SizedBox(width: 12),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// System entry rename dialog: display name is stored in prefs (empty = restore l10n default).
  Future<void> _showSystemEntryRenameDialog(
    BuildContext context,
    String entryKey,
    StateSetter setModalState,
  ) async {
    final theme = Theme.of(context);
    final String initial;
    final String fallback;
    if (entryKey == PreferencesService.sysCustomKey) {
      fallback = L10n.of(context).ui_show_custom_entry;
      initial =
          PreferencesService.getCustomEntryLabel() ?? fallback;
    } else if (entryKey == PreferencesService.sysTransfersKey) {
      fallback = L10n.of(context).ui_transfers;
      initial = PreferencesService.getTransfersEntryLabel() ?? fallback;
    } else {
      fallback = L10n.of(context).cat_settings;
      initial = PreferencesService.getSettingsEntryLabel() ?? fallback;
    }
    final controller = TextEditingController(text: initial);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: theme.scaffoldBackgroundColor,
          title: Text(
            L10n.of(dialogContext).msgc8ce4b36,
            style: theme.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: InputDecoration(
              hintText: L10n.of(dialogContext).msgf139c5cf,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.1),
                ),
              ),
            ),
            onSubmitted: (_) => Navigator.of(dialogContext).pop(),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(L10n.of(dialogContext).ui_cancel),
            ),
            TextButton(
              onPressed: () {
                final newLabel = controller.text.trim();
                if (newLabel.isNotEmpty) {
                  if (entryKey == PreferencesService.sysCustomKey) {
                    PreferencesService.saveCustomEntryLabel(newLabel);
                  } else if (entryKey ==
                      PreferencesService.sysTransfersKey) {
                    PreferencesService.saveTransfersEntryLabel(newLabel);
                  } else {
                    PreferencesService.saveSettingsEntryLabel(newLabel);
                  }
                }
                Navigator.of(dialogContext).pop();
                setModalState(() {});
                // Category page grid synchronously refreshes display name
                context.read<MediaProvider>().notifyListeners();
              },
              child: Text(
                L10n.of(dialogContext).ui_done,
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: theme.colorScheme.primary,
                ),
              ),
            ),
          ],
        );
      },
    );
  }


  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Consumer<FileManagerProvider>(
      builder: (context, fileManager, _) {
        return Consumer<MediaProvider>(
          builder: (context, provider, child) {
            return DraggableScrollableSheet(
              initialChildSize: 0.7,
              minChildSize: 0.4,
              maxChildSize: 0.95,
              expand: false,
              builder: (context, scrollController) {
                // Unify the complete order: the configuration area list and the category page grid share a chain.
                // Dragging on either side writes back full_grid_order and synchronizes categoryOrder.
                final fullOrder = PreferencesService.resolveFullOrder(
                  provider.categoryOrder,
                );
                // Trigger scrolling after first render completes
                if (!_hasScrolledToTarget &&
                    widget.initialExpandLabelKey != null) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    _scrollToTargetItem(scrollController, fullOrder);
                  });
                }

                return StatefulBuilder(
                  builder: (context, setModalState) {
                    final gridColumns = fileManager.categoriesGridColumns;
                    final cardStyle = fileManager.categoryCardStyle;
                    final activeCats = provider.activeCategories;
                    final categoriesMap =
                        QuickCategoriesGrid.getAllCategoriesMap(
                          context,
                          isDark,
                          widget.onNavigateTab,
                        );

                    return Column(
                      children: [
                        const SizedBox(height: 12),
                        Container(
                          width: 40,
                          height: 4,
                          decoration: BoxDecoration(
                            color: Colors.grey.withValues(alpha: 0.3),
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                        const SizedBox(height: 16),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 20.0),
                          child: Center(
                            child: Text(
                              L10n.of(context).msge7d18d73,
                              style: theme.textTheme.titleLarge?.copyWith(
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                        // All the following content (number of columns / bottom navigation bar switch / slot configuration / display custom entrance /
                        // Add button/category list) and put them in the header of ReorderableListView
                        // Scroll along with the list. They must not be treated as fixed children of Column: fixed children will
                        // The viewport of the Expanded list is squeezed to 0, causing the lower switch to be neither visible nor pulled up.
                        Expanded(
                          child: ReorderableListView.builder(
                            scrollController: scrollController,
                            physics: const BouncingScrollPhysics(),
                            padding: EdgeInsets.only(
                              bottom:
                                  MediaQuery.paddingOf(context).bottom + 16,
                            ),
                            onReorder: (oldIndex, newIndex) {
                              if (newIndex > oldIndex) newIndex -= 1;
                              final fullOrder = PreferencesService
                                  .resolveFullOrder(provider.categoryOrder);
                              if (oldIndex < 0 ||
                                  oldIndex >= fullOrder.length) {
                                setModalState(() {});
                                return;
                              }
                              final item = fullOrder.removeAt(oldIndex);
                              fullOrder.insert(
                                newIndex.clamp(0, fullOrder.length),
                                item,
                              );
                              PreferencesService.saveFullGridOrder(fullOrder);
                              // Synchronize the classification sequence (the classification part is written back to the provider)
                              final newCatOrder = fullOrder
                                  .where((e) =>
                                      !PreferencesService.isSysEntryKey(e))
                                  .toList();
                              provider.setCategoryOrder(newCatOrder);
                              setModalState(() {});
                            },
                            itemCount: fullOrder.length,
                            itemBuilder: (context, index) {
                              final key = fullOrder[index];
                              // System entry line (customization/transmission/settings): isomorphic to the classification item,
                              // Can be switched, renamed, and sorted by dragging (drag and drop means two-way synchronization)
                              if (PreferencesService.isSysEntryKey(key)) {
                                return _buildSysEntryListItem(
                                  context,
                                  key,
                                  setModalState,
                                );
                              }
                              final cat = categoriesMap[key];
                              if (cat == null)
                                return const SizedBox.shrink(
                                  key: ValueKey('empty'),
                                );

                              final isEnabled = activeCats.contains(key);

                              return Container(
                                key: _getItemKey(key),
                                child: CategoryItemWidget(
                                  key: ValueKey(key),
                                  label: key,
                                  cat: cat,
                                  isEnabled: isEnabled,
                                  provider: provider,
                                  index: index,
                                ),
                              );
                            },
                            header: Column(
                              children: [
                        // ===== Navigation bar settings area (**Only navigation bar related settings are placed above the dividing line**) =====
                        // "Display per line", "Category card style" and "Add file/folder shortcut"
                        // It belongs to the category page settings and has been moved down below the separator line (see the end of the header).
                        // Let the paragraph above become a pure "navigation bar configuration".
                        // ===== Navigation bar (issue #42: Title changed to "Show navigation bar") =====
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20.0,
                            vertical: 4.0,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  L10n.of(context).ui_show_nav_bar,
                                  style: theme.textTheme.titleLarge?.copyWith(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 16,
                                  ),
                                ),
                              ),
                              // Master switch: bottom 4-tab folded and hidden when closed
                              Switch(
                                value: context
                                    .watch<FileManagerProvider>()
                                    .bottomNavBarEnabled,
                                onChanged: (v) {
                                  context
                                      .read<FileManagerProvider>()
                                      .setBottomNavBarEnabled(v);
                                  setModalState(() {});
                                },
                              ),
                            ],
                          ),
                        ),
                        // When the main switch is turned off, all navigation bar sub-settings below (opacity / permanent /
                        // Position/slot configuration) is hidden and hidden as a whole, and is only displayed in the open state——
                        // Avoid turning off the navigation bar and leaving a screen of settings that won’t take effect even if you change them.
                        // The slot area originally read PreferencesService separately, but now it is unified into this condition.
                        // (`watch` driven, toggle switch by setModalState /
                        // notifyListeners triggers reconstruction, collapse/expand takes effect immediately).
                        if (context.watch<FileManagerProvider>().bottomNavBarEnabled) ...[
                        // ===== Navigation bar opacity (issue #42) =====
                        // Shared with the slider in the "Settings → General & Behavior → Navigation Bar Settings" panel
                        // The same provider state (NavBarOpacitySlider), two-way synchronization.
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20.0,
                            vertical: 4.0,
                          ),
                          child: NavBarOpacitySlider(
                            provider: context.watch<FileManagerProvider>(),
                            onChanged: () => setModalState(() {}),
                          ),
                        ),
                        // ===== The navigation bar is permanent (4-tab is also displayed on other pages) =====
                        // Same name as the switch in the "Settings → General & Behavior → Navigation Bar" panel
                        // Sharing the same provider state, the two places are synchronized in both directions.
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20.0,
                            vertical: 4.0,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  L10n.of(context).ui_persistent_tab_bar,
                                  style: theme.textTheme.titleLarge?.copyWith(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 16,
                                  ),
                                ),
                              ),
                              Switch(
                                value: context
                                    .watch<FileManagerProvider>()
                                    .persistentTabBar,
                                onChanged: (v) {
                                  context
                                      .read<FileManagerProvider>()
                                      .setPersistentTabBar(v);
                                  setModalState(() {});
                                },
                              ),
                            ],
                          ),
                        ),
                        // ===== Navigation bar position (top / bottom) =====
                        // Shares the same provider state with the "Settings → General and Behavior → Navigation Bar" panel.
                        // So it is always consistent with the switch above and the panel on the settings page (two-way synchronization).
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20.0,
                            vertical: 4.0,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  L10n.of(context).ui_show_bottom_action_bar,
                                  style: theme.textTheme.titleLarge?.copyWith(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 16,
                                  ),
                                ),
                              ),
                              const NavBarPositionDropdown(),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20.0,
                            vertical: 2.0,
                          ),
                          child: Text(
                            L10n.of(context).ui_bottom_tab_custom_hint,
                            style: TextStyle(
                              fontSize: 13,
                              color: theme.colorScheme.onSurface
                                  .withValues(alpha: 0.6),
                            ),
                          ),
                        ),
                        // Slot configuration area: Long press switching and sorting of 5 slots (incorporated into the main switch condition above).
                        // Slot 5 is closed by default ("Close" is displayed on the line), in the "Custom Entry"
                        // Select Page Select to open the page, and select "Close" to hide it.
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 20.0,
                              vertical: 2.0,
                            ),
                            child: Text(
                              L10n.of(context).ui_long_press_switch,
                              style: TextStyle(
                                fontSize: 11,
                                color: theme.colorScheme.onSurface
                                    .withValues(alpha: 0.5),
                              ),
                            ),
                          ),
                          BottomTabSlotRow(slot: 0),
                          BottomTabSlotRow(slot: 1),
                          BottomTabSlotRow(slot: 2),
                          BottomTabSlotRow(slot: 3),
                          BottomTabSlotRow(slot: 4),
                        ],
                        const SizedBox(height: 8),
                        const Divider(),
                        // ===== Category page setting area (**below** the dividing line, above "System") =====
                        // Above the dividing line, only the settings related to the navigation bar are left; the following three items belong to the category page itself.
                        // Presentation method, so focus on it here. The list (including "system") follows.
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20.0,
                            vertical: 8.0,
                          ),
                          child: Text(
                            L10n.of(context).ui_category_settings,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              letterSpacing: 0.4,
                              color: theme.colorScheme.primary,
                            ),
                          ),
                        ),
                        // ===== Display per row (2 / 3 / 4 columns) =====
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20.0,
                            vertical: 8.0,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  L10n.of(context).ui_columns_per_row,
                                  style: theme.textTheme.titleLarge?.copyWith(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 16,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 16),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                decoration: BoxDecoration(
                                  color: theme.colorScheme.surfaceVariant.withValues(alpha: 0.3),
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(
                                    color: theme.colorScheme.onSurface.withValues(alpha: 0.1),
                                  ),
                                ),
                                child: DropdownButton<int>(
                                  value: gridColumns,
                                  isDense: true,
                                  underline: const SizedBox(),
                                  icon: const Icon(Icons.arrow_drop_down),
                                  borderRadius: BorderRadius.circular(8),
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                                  ),
                                  items: [
                                    DropdownMenuItem(
                                      value: 2,
                                      child: Text(L10n.of(context).ui_2columns),
                                    ),
                                    DropdownMenuItem(
                                      value: 3,
                                      child: Text(L10n.of(context).ui_3columns),
                                    ),
                                    DropdownMenuItem(
                                      value: 4,
                                      child: Text(L10n.of(context).ui_4columns),
                                    ),
                                  ],
                                  onChanged: (val) {
                                    if (val != null) {
                                      context.read<FileManagerProvider>().setCategoriesGridColumns(val);
                                      setModalState(() {});
                                    }
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                        // ===== Category card style (bottom box + border / minimalist / list) =====
                        // 0/1 Only switches the **decoration layer** (background/border/shadow) of the category page grid card,
                        // Icons, titles, counts, and descriptions are all preserved; 2 = list style, entire grid
                        // Change to vertical single column row (icon + name on left, count on right). The default is minimalist.
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20.0,
                            vertical: 8.0,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  L10n.of(context).ui_category_card_style,
                                  style: theme.textTheme.titleLarge?.copyWith(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 16,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 16),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                decoration: BoxDecoration(
                                  color: theme.colorScheme.surfaceVariant.withValues(alpha: 0.3),
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(
                                    color: theme.colorScheme.onSurface.withValues(alpha: 0.1),
                                  ),
                                ),
                                child: DropdownButton<int>(
                                  value: cardStyle,
                                  isDense: true,
                                  underline: const SizedBox(),
                                  icon: const Icon(Icons.arrow_drop_down),
                                  borderRadius: BorderRadius.circular(8),
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                                  ),
                                  items: [
                                    DropdownMenuItem(
                                      value: 0,
                                      child: Text(L10n.of(context).ui_category_card_style_filled),
                                    ),
                                    DropdownMenuItem(
                                      value: 1,
                                      child: Text(L10n.of(context).ui_category_card_style_minimal),
                                    ),
                                    DropdownMenuItem(
                                      value: 2,
                                      child: Text(L10n.of(context).ui_category_card_style_list),
                                    ),
                                  ],
                                  onChanged: (val) {
                                    if (val != null) {
                                      context.read<FileManagerProvider>().setCategoryCardStyle(val);
                                      setModalState(() {});
                                    }
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                        // ===== Add file/folder shortcut =====
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 20.0),
                          child: OutlinedButton.icon(
                            icon: const Icon(Broken.add, size: 20),
                            label: Text(
                              L10n.of(context).msg944d5ecd,
                              style: TextStyle(fontWeight: FontWeight.bold),
                            ),
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size.fromHeight(46),
                              foregroundColor: theme.colorScheme.primary,
                              side: BorderSide(
                                color: theme.colorScheme.primary.withValues(
                                  alpha: 0.5,
                                ),
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                              ),
                            ),
                            onPressed: () async {
                              final paths = await InternalFilePickerScreen.show(
                                context,
                                rootPath: fileManager.rootPath,
                              );
                              if (paths != null && paths.isNotEmpty) {
                                for (final p in paths) {
                                  provider.addCustomShortcut(p);
                                }
                              }
                            },
                          ),
                        ),
                        const SizedBox(height: 8),
                        // "Long press the icon and drag to arrange the category icons" Tip: Close the category list below
                        // Above the switch row (the default first row is "System") - this is the list described
                        // Long press and drag to sort and scroll along with the list.
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20.0,
                            vertical: 4.0,
                          ),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              L10n.of(context).msg445a43cb,
                              style: TextStyle(
                                color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                );
              },
            );
          },
        );
      },
    );
  }
}

class CategoryItemWidget extends StatefulWidget {
  final String label;
  final Map<String, dynamic> cat;
  final bool isEnabled;
  final MediaProvider provider;
  final int index;

  const CategoryItemWidget({
    super.key,
    required this.label,
    required this.cat,
    required this.isEnabled,
    required this.provider,
    required this.index,
  });

  @override
  State<CategoryItemWidget> createState() => _CategoryItemWidgetState();
}

class _CategoryItemWidgetState extends State<CategoryItemWidget> {
  Future<void> _showRenameDialog(BuildContext context) async {
    final theme = Theme.of(context);
    final currentLabel = widget.cat['label'] as String;
    final TextEditingController controller = TextEditingController(
      text: currentLabel,
    );

    await showDialog<void>(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: theme.scaffoldBackgroundColor,
          title: Text(
            L10n.of(context).msgc8ce4b36,
            style: theme.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: InputDecoration(
              hintText: L10n.of(context).msgf139c5cf,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.1),
                ),
              ),
            ),
            onSubmitted: (_) {
              Navigator.of(context).pop();
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(L10n.of(context).ui_cancel),
            ),
            TextButton(
              onPressed: () {
                final newLabel = controller.text.trim();
                if (newLabel.isNotEmpty) {
                  widget.provider.renameCategory(widget.label, newLabel);
                }
                Navigator.of(context).pop();
              },
              child: Text(
                L10n.of(context).ui_done,
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: theme.colorScheme.primary,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

@override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isCustom = widget.cat['isCustom'] == true;
    final label = widget.label;
    final color = widget.cat['color'] as Color;
    final icon = widget.cat['icon'] as IconData;

    final isStandardCategory = const [
      'Images',
      'Videos',
      'Audio',
      'Documents',
      'Archives',
      'Download',
      'APKs',
      'Screenshots',
      'Recent',
    ].contains(label);

    final customPaths = widget.provider.customCategoryPaths[label] ?? [];

    return Column(
      key: ValueKey(label),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          leading: Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.15),
              shape: BoxShape.rectangle,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Icon(icon, color: color, size: 22),
          ),
          title: Row(
            children: [
              Expanded(
                child: Text(
                  widget.cat['label'] as String,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 15,
                  ),
                ),
              ),
            ],
          ),
          subtitle: isCustom
              ? Text(
                  widget.cat['path'] as String,
                  style: TextStyle(
                    fontSize: 11,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                )
              : (isStandardCategory && customPaths.isNotEmpty
                    ? Text(
                        L10n.of(
                          context,
                        ).ui_added_custom_paths(customPaths.length),
                        style: TextStyle(
                          fontSize: 11,
                          color: theme.colorScheme.primary,
                          fontWeight: FontWeight.w500,
                        ),
                      )
                    : null),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isCustom) ...[
                IconButton(
                  icon: const Icon(
                    Broken.trash,
                    color: Colors.redAccent,
                    size: 20,
                  ),
                  tooltip: L10n.of(context).msg94733bec,
                  onPressed: () => widget.provider.removeCustomShortcut(label),
                ),
                const SizedBox(width: 4),
              ],
              IconButton(
                icon: const Icon(Icons.edit, color: Colors.grey, size: 20),
                tooltip: L10n.of(context).msgc8ce4b36,
                onPressed: () => _showRenameDialog(context),
              ),
              const SizedBox(width: 4),
              Switch(
                value: widget.isEnabled,
                activeColor: theme.colorScheme.primary,
                onChanged: (val) => widget.provider.toggleCategory(label),
              ),
              const SizedBox(width: 12),
            ],
          ),
        ),
      ],
    );
  }
}
/// Bottom navigation configuration row for individual slots (1-5).
///
/// The slot configuration area of the "Custom Shortcut" page **shares** this component with the
/// "Settings → Navigation Bar Settings" panel: both sides read and write the same
/// [PreferencesService] key (`bottom_tab_slot_<n>` and `_enabled`), so they are naturally
/// synchronized; after the change, [FileManagerProvider.notifyListeners] is called, both `watch` /
/// `Consumer` will be refreshed immediately (this component itself is also `watch` one copy,
/// regardless of whether the ancestor subscribed).
///
/// Inline semantics: Title "Position N" + current entry name (open = theme color / closed = gray
/// text) + right arrow. Click to pop up [QuickCategoriesGrid.showBottomTabPicker]: Select the page
/// = open the slot, select "Close" = only hide (the original configuration is retained), select
/// "Restore to Default" = clear the custom configuration and switch values.
class BottomTabSlotRow extends StatelessWidget {
  const BottomTabSlotRow({super.key, required this.slot, this.margin});

  /// Slot index (0..4).
  final int slot;

  /// Margins. The default is the same as the "Custom Shortcut" page (20 left and right); the
  /// "Navigation Bar Settings" panel itself has 24 left and right padding, pass 0 to avoid double
  /// indentation.
  final EdgeInsetsGeometry? margin;

  @override
  Widget build(BuildContext context) {
    // Self-subscription provider: After changes, it can be refreshed immediately regardless of whether the ancestor is watching or not.
    context.watch<FileManagerProvider>();
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final cfg = PreferencesService.getBottomTabSlotConfig(slot);
    final enabled = PreferencesService.getBottomTabSlotEnabled(slot);
    final label = enabled
        ? _slotLabel(context, slot, cfg)
        : l10n.ui_bottom_tab_slot_disabled;
    return Padding(
      padding: margin ?? const EdgeInsets.symmetric(horizontal: 20.0, vertical: 3.0),
      child: Material(
        color: theme.colorScheme.surfaceVariant.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () async {
            final picked = await QuickCategoriesGrid.showBottomTabPicker(
              context,
              slot: slot,
              current: cfg,
            );
            if (picked == null) return;
            if (picked['type'] == 'disabled') {
              // Close: Only the slot is hidden, and the original configuration is retained (reselecting the page will restore the display).
              await PreferencesService.saveBottomTabSlotEnabled(slot, false);
            } else if (picked['type'] == 'reset') {
              await PreferencesService.saveBottomTabSlotConfig(slot, null);
              // Restore the default and clear the custom value of the switch (1-4 is on by default, 5 is off by default).
              await PreferencesService.clearBottomTabSlotEnabled(slot);
            } else {
              await PreferencesService.saveBottomTabSlotConfig(slot, picked);
              // Select a specific page = reopen the slot.
              await PreferencesService.saveBottomTabSlotEnabled(slot, true);
            }
            // Real-time refresh of bottom bar: Both HomeScreen and bottom bar use fine-grained select, normal
            // notifyListeners() does not override the slot configuration; the bottom bar must be notified with a dedicated version number
            // Reread slot visibility/entry on disk (while BottomTabSlotRow fully watches
            // That row on this page will also be refreshed).
            if (context.mounted) {
              context.read<FileManagerProvider>().refreshBottomTabSlots();
            }
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.ui_bottom_tab_slot(slot + 1),
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: Text(
                    label,
                    textAlign: TextAlign.end,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      // The gray text in the closed state is weakened and distinguished from the theme color of the "selected page".
                      color: enabled
                          ? theme.colorScheme.primary
                          : theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                ),
                Icon(
                  Icons.chevron_right,
                  size: 18,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The current display name of the slot: default built-in page/category page entry/shortcut name.
  static String _slotLabel(
    BuildContext context,
    int slot,
    Map<String, String>? cfg,
  ) {
    final l10n = L10n.of(context);
    if (cfg == null) {
      switch (slot) {
        case 0:
          return l10n.cat_quick_categories;
        case 1:
          return l10n.ui_file;
        case 3:
          // Starting from v3.4b2, slot 4 defaults to "Latest" (the original "Settings" has been replaced)
          return l10n.cat_recent;
        case 4:
          // Slot 5 defaults to "Toolbox" (when not configured after opening).
          return l10n.cat_toolbox;
        default:
          return l10n.ui_transfers;
      }
    }
    if (cfg['type'] == 'builtin') {
      switch (cfg['key']) {
        case 'tab_categories':
          return l10n.cat_quick_categories;
        case 'tab_files':
          return l10n.ui_file;
        case 'tab_settings':
          return l10n.cat_settings;
        case 'tab_recent':
          return l10n.cat_recent;
        default:
          return l10n.ui_transfers;
      }
    }
    if (cfg['type'] == 'remote') {
      for (final conn in NetworkConnectionsService.getConnections()) {
        if (conn.id == cfg['key']) return conn.name;
      }
      return l10n.ui_transfers; // Connection deleted: hidden display
    }
    if (cfg['type'] == 'custom_entry') {
      return PreferencesService.getCustomEntryLabel() ??
          l10n.ui_show_custom_entry;
    }
    final map = QuickCategoriesGrid.getAllCategoriesMap(
      context,
      Theme.of(context).brightness == Brightness.dark,
      (index) {},
    );
    final entry = map[cfg['key']];
    if (entry != null) return entry['label'] as String;
    // What to know when the configuration fails (the shortcut is deleted, etc.): The default built-in page is displayed by slot.
    if (slot == 4) return l10n.cat_toolbox;
    return slot == 3 ? l10n.cat_recent : l10n.ui_transfers;
  }
}
