import 'package:flutter/material.dart';

import '../../core/icon_fonts/broken_icons.dart';
import '../widgets/persistent_nav_bar_scope.dart';
import '../widgets/quick_categories_grid.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'more_settings_screen.dart';
import '../widgets/circled_back_button.dart';

/// "Category page settings" sub-page: holds only the settings that affect the home screen (category page).
///
/// Pure UI reorganization (split off from the original main list / "General & behavior"): this page holds no new state;
/// the entry opens the "Customize shortcuts" dialog directly, backed by the same provider / preference storage.
/// (The original selectionActionBarList "Nav bar settings" entry and "Hide action bar labels" switch
/// were moved up to a top-level "Nav bar and bottom bar" entry and a NavBarSettingsSheet panel item, respectively; see
/// the main list in more_settings_screen.dart and nav_bar_settings_sheet.dart.)
class CategorySettingsScreen extends StatelessWidget {
  const CategorySettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    // "Nav bar persists on other pages": when enabled, this page (a full-screen route) also shows the same bottom
    // 4-tab bar as the home screen — tapping returns home via HomeScreen.pendingTabSwitch and switches to that tab;
    // when the switch is off, it returns to this page unchanged, matching the behavior before integration.
    return PersistentNavBarScope(
      child: Scaffold(
      appBar: AppBar(
        title: Text(L10n.of(context).ui_settings_category_page),
        leading: const CircledBackButton(),
      ),
      body: SafeArea(
        child: ListView(
          physics: const BouncingScrollPhysics(),
          padding: EdgeInsets.only(top: 16, left: 16, right: 16, bottom: MediaQuery.paddingOf(context).bottom + 16),
          children: [
            // Home screen customization: reorder / show or hide the category page's quick category cards (all original homeScreenList items).
            SettingsTile(
              icon: Broken.setting_2,
              title: L10n.of(context).msge7d18d73,
              subtitle: L10n.of(context).msg036fe6a4,
              onTap: () => QuickCategoriesGrid.showCustomizeDialog(context),
            ),
          ],
        ),
      ),
      ),
    );
  }
}
