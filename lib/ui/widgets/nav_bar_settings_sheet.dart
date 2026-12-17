
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/file_manager_provider.dart';
import '../../services/preferences_service.dart';
// ⚠️ forms an import ring with quick_categories_grid.dart (there is also import from this file)
// NavBarPositionDropdown/NavBarOpacitySlider) - Dart allows loops, runtime by symbol
// Parsing, no initialization order problem. BottomTabSlotRow is defined over there. This panel reuses the same component.
// Only in this way can the 5 slot entrances of the "Settings Panel" and "Customized Shortcut" pages be always synchronized.
import 'quick_categories_grid.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

/// Unified "Navigation Bar" settings panel: The settings page and the "Custom Shortcuts" page share
/// the same implementation.
///
/// The two entries are naturally bidirectionally synchronized - they only read and write the same pair of fields on [FileManagerProvider]
/// (And place each to `PreferencesService`):
/// * [FileManagerProvider.bottomNavBarEnabled] - Show/Hide (original "Show Navigation Bar" switch)
/// * [FileManagerProvider.showBottomActionBar] - Position: true=bottom / false=top
/// (The field name is a historical relic: it determines who is at the top of the "4-tab navigation bar" and the "row of tool buttons" at the same time.
/// See `home_screen.dart` of `_buildNavTopBar` / `_buildNavBottomBar`)
///
/// The panel uses [Consumer] to subscribe to the provider, so the switch and position will be
/// refreshed in real time with external changes (for example, if the user returns to the custom
/// page after making changes, the latest value will be displayed).
///
/// A new "Navigation Bar Opacity" slider has been added since issue #42: it shares the
/// [FileManagerProvider.navBarOpacity] field with the slider on the "Custom Shortcuts" page, and
/// the two places are synchronized in both directions.
class NavBarSettingsSheet {
  const NavBarSettingsSheet._();

  static Future<void> show(BuildContext context) {
    final theme = Theme.of(context);
    return showModalBottomSheet<void>(
      context: context,
      // The panel content is slightly higher than the default upper limit (screen 9/16), and the German/Russian long copy + system large font size
      // It will be higher, so let it adapt to the height according to the content (another layer of scrolling bottom is placed inside).
      isScrollControlled: true,
      backgroundColor: theme.scaffoldBackgroundColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => const _NavBarSettingsSheetBody(),
    );
  }
}

class _NavBarSettingsSheetBody extends StatelessWidget {
  const _NavBarSettingsSheetBody();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    return SafeArea(
      child: SingleChildScrollView(
        child: Consumer<FileManagerProvider>(
          builder: (context, fileManager, _) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: theme.colorScheme.onSurface.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  // Title + main switch on the same line. Use [ui_nav_bar_settings] for the title ("Navigation Bar Settings",
                  // Same as the title of the item on the settings page); use [ui_show_nav_bar] for the switch copy
                  // ("Show navigation bar", wording requested by issue #42),
                  // It is the same state as the switch with the same name on the "Custom Shortcut" page.
                  Text(
                    l10n.ui_nav_bar_settings,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          l10n.ui_show_nav_bar,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color:
                                theme.colorScheme.onSurface.withValues(alpha: 0.75),
                          ),
                        ),
                      ),
                      Switch(
                        value: fileManager.bottomNavBarEnabled,
                        activeColor: theme.colorScheme.primary,
                        onChanged: (v) => fileManager.setBottomNavBarEnabled(v),
                      ),
                    ],
                  ),
                  Text(
                    l10n.msg309e2a28,
                    style: TextStyle(
                      fontSize: 13,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                  const SizedBox(height: 20),
                  // ===== Navigation bar opacity (issue #42) =====
                  // Shares the same provider state with the slider on the "Custom Shortcut" page.
                  // Two-way synchronization. The slider only changes the background transparency and does not affect the switch/position.
                  NavBarOpacitySlider(provider: fileManager),
                  const SizedBox(height: 12),
                  // "Navigation Bar Permanent": Pages entered from the category page/drawer when opened also retain the bottom
                  // 4-tab (occupies only the body area); closing will restore the entire page to full screen.
                  // Shares the same provider state with the switch of the same name in the "Custom Shortcuts" page.
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          l10n.ui_persistent_tab_bar,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color:
                                theme.colorScheme.onSurface.withValues(alpha: 0.75),
                          ),
                        ),
                      ),
                      Switch(
                        value: fileManager.persistentTabBar,
                        activeColor: theme.colorScheme.primary,
                        onChanged: (v) => fileManager.setPersistentTabBar(v),
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  // ===== Text and labels (incorporated into the v2.2 settings page reorganization) =====
                  // The following three switches were originally in the "General and Behavior" subpage of the settings page and were merged into this panel with the reorganization;
                  // The status is still [FileManagerProvider] with the same field (keeping the shared prefs placement),
                  // Natural two-way synchronization with inline entries in the settings page search state.
                  // Key verification conclusion: "Hide Android Navigation Bar" (hideNavigationBar, hide **system**
                  // Navigation Bar/Immersive Mode, see main.dart's SystemChrome call) with the above
                  // "Show navigation bar" (bottomNavBarEnabled, 4-tab bottom bar in the application) is **two
                  // Different states** are not the front and back of the same switch, so both are retained and not merged.
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          l10n.ui_hide_nav_labels,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: theme.colorScheme.onSurface
                                .withValues(alpha: 0.75),
                          ),
                        ),
                      ),
                      Switch(
                        value: fileManager.hideNavLabels,
                        activeColor: theme.colorScheme.primary,
                        onChanged: (v) => fileManager.toggleHideNavLabels(),
                      ),
                    ],
                  ),
                  Text(
                    l10n.msgce732d8a,
                    style: TextStyle(
                      fontSize: 13,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          l10n.msga1fbf3c6,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: theme.colorScheme.onSurface
                                .withValues(alpha: 0.75),
                          ),
                        ),
                      ),
                      Switch(
                        value: fileManager.hideNavigationBar,
                        activeColor: theme.colorScheme.primary,
                        onChanged: (v) => fileManager.toggleHideNavigationBar(),
                      ),
                    ],
                  ),
                  Text(
                    l10n.msg02dddc02,
                    style: TextStyle(
                      fontSize: 13,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          l10n.ui_hide_action_text,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: theme.colorScheme.onSurface
                                .withValues(alpha: 0.75),
                          ),
                        ),
                      ),
                      Switch(
                        value: fileManager.hideActionText,
                        activeColor: theme.colorScheme.primary,
                        onChanged: (v) => fileManager.toggleHideActionText(),
                      ),
                    ],
                  ),
                  Text(
                    l10n.msg9b7639ac,
                    style: TextStyle(
                      fontSize: 13,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                  const SizedBox(height: 20),
                  // ===== Navigation bar position (top / bottom) =====
                  // The style is **exactly the same** as the "Custom Shortcut" page: title row + in-row drop-down box
                  // ([NavBarPositionDropdown], read and write the same provider field, two-way synchronization).
                  // The two choices of position are deliberately **not disabled** when "the navigation bar is hidden": whether to hide or not and where to place it
                  // Two independent things, allowing you to set the position first and then turn on the switch, saving one round trip.
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          l10n.ui_show_bottom_action_bar,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: theme.colorScheme.onSurface
                                .withValues(alpha: 0.75),
                          ),
                        ),
                      ),
                      const NavBarPositionDropdown(),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    l10n.ui_bottom_tab_custom_hint,
                    style: TextStyle(
                      fontSize: 13,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    l10n.ui_long_press_switch,
                    style: TextStyle(
                      fontSize: 11,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                  // ===== 5 slot entrances =====
                  // Shared with the slot configuration area of the "Custom Shortcut" page [BottomTabSlotRow]
                  // (With the same PreferencesService key, changes on both sides are synchronized immediately).
                  // Deliberately **not collapse with the "Show Navigation Bar" switch**: the same position as above,
                  // You can also configure the slot first when the navigation bar is closed, and it will take effect when it is opened.
                  // The panel itself has about 24 padding, and the slot row margin is passed 0 to avoid double indentation.
                  for (var slot = 0; slot < 5; slot++)
                    BottomTabSlotRow(slot: slot, margin: EdgeInsets.zero),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

/// "Navigation bar position" drop-down selector (top | bottom) for use within the "Custom Shortcut"
/// page.
///
/// The style is deliberately consistent with the "Display per row" rows on the same page (same
/// rounded 8 container + background + stroke + drop-down arrow), so that the control style of the
/// entire settings list is unified; previously, segmented buttons were used, which were
/// inconsistent with the appearance of the drop-down boxes in adjacent rows.
///
/// Read and write the same provider status as [NavBarSettingsSheet], so it, the "Navigation Bar"
/// switch above, and the panel on the settings page are always consistent (two-way
/// synchronization); here use `context.watch` to subscribe, and the control itself will refresh
/// after switching.
class NavBarPositionDropdown extends StatelessWidget {
  const NavBarPositionDropdown({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final fileManager = context.watch<FileManagerProvider>();
    final isBottom = fileManager.showBottomActionBar;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceVariant.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: theme.colorScheme.onSurface.withValues(alpha: 0.1),
        ),
      ),
      child: DropdownButton<bool>(
        value: isBottom,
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
          DropdownMenuItem(value: false, child: Text(l10n.msge34c23ff)),
          DropdownMenuItem(value: true, child: Text(l10n.msg8c414b06)),
        ],
        onChanged: (val) {
          if (val != null) fileManager.setBottomActionBar(val);
        },
      ),
    );
  }
}

/// "Navigation bar opacity" slider (issue #42).
///
/// The [NavBarSettingsSheet] of the settings page shares this component with the "Custom Shortcut"
/// page - the two places are only read and write [FileManagerProvider.navBarOpacity] in the same
/// state, with natural two-way synchronization, and there will be no "changed in one place and the
/// old value in the other place".
///
/// Value semantics: left end [PreferencesService.kNavBarMinOpacity] (most transparent) → right end
/// 1.0 (**Pure solid bottom**, at this time the bottom bar skips the background blur, see
/// [LiquidGlassPanel.surfaceOpacity]). When not customized (provider is null), render according to
/// [PreferencesService.kNavBarDefaultOpacity] (100% solid).
///
/// The "restore default" button only appears after the user has actually dragged it: showing it
/// without changing it makes it appear that the current value is wrong.
class NavBarOpacitySlider extends StatelessWidget {
  const NavBarOpacitySlider({
    super.key,
    required this.provider,
    this.onChanged,
  });

  final FileManagerProvider provider;

  /// Additional callback after dragging (used by the "Custom Shortcut" page to trigger bottom panel
  /// rebuilding).
  final VoidCallback? onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final brightness = theme.brightness;
    final value = provider.navBarOpacityFor(brightness);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                l10n.ui_nav_bar_opacity,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.75),
                ),
              ),
            ),
            // The percentage makes "how much" to read at a glance; the slider itself makes it difficult to see the difference on a small screen.
            Text(
              '${(value * 100).round()}%',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: theme.colorScheme.primary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            if (provider.navBarOpacity != null)
              Padding(
                padding: const EdgeInsets.only(left: 4),
                child: TextButton(
                  onPressed: () {
                    provider.resetNavBarOpacity();
                    onChanged?.call();
                  },
                  style: TextButton.styleFrom(
                    minimumSize: Size.zero,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Text(
                    l10n.ui_nav_bar_opacity_reset,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ),
          ],
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3,
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
          ),
          child: Slider(
            value: value.clamp(PreferencesService.kNavBarMinOpacity, 1.0),
            min: PreferencesService.kNavBarMinOpacity,
            max: 1.0,
            activeColor: theme.colorScheme.primary,
            onChanged: (v) {
              provider.setNavBarOpacity(v);
              onChanged?.call();
            },
          ),
        ),
        Text(
          l10n.ui_nav_bar_opacity_hint,
          style: TextStyle(
            fontSize: 11.5,
            color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
          ),
        ),
      ],
    );
  }
}
