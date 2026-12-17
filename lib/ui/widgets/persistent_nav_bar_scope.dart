import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/file_manager_provider.dart';
import '../screens/home_screen.dart';
import 'z3nf113_bottom_nav_bar.dart';

/// The **scope wrapper** of "persistentTabBar" (persistentTabBar).
///
/// Background: After the bottom bar is restructured into LiquidBottomBar, the switch is only for
/// provider reading and writing, without any UI consumption point. The newly added subpages
/// (General/Category Page/Browse Page Settings and each grouped subpage) after setting
/// reorganization (v2.2/v2.3) are all full-screen MaterialPageRoute, and the bottom bar is
/// invisible after covering the HomeScreen; this component allows these pages to also display the
/// same bottom 4-tab as the homepage when the switch is turned on.
///
/// Behavior:
/// · `persistentTabBar == false` (or the navigation bar master switch is turned off): return child as is,
/// The page is exactly the same as before access (zero overhead, zero packages);
/// · `true`: Cover the child with a layer of `Scaffold(bottomNavigationBar: Z3nF113BottomNavBar)`,
/// The bottom column style has the same origin as the homepage (same component, same subscription), and backgroundColor takes
/// `scaffoldBackgroundColor` is consistent with the default background of each sub-page Scaffold.
/// Automatically follow the theme under dark / AMOLED.
///
/// Subscription using `context.select`: In the same frame as the "Navigation Bar Settings" panel or
/// the custom shortcut page toggle switch (provider.notifyListeners), this component will be
/// rebuilt and the bottom bar will appear/collapse immediately, without re-entering the page.
///
/// Cross-routing tab click: The bottom bar rendered by this component is in the **Full Screen
/// Route** outside the homepage. Clicking cannot directly operate HomeScreen's IndexedStack -
/// transferred via the static notifier `HomeScreen.pendingTabSwitch`: After the host monitors,
/// return to the homepage root route (popUntil) and then execute the existing page cutting/slot
/// opening logic.
///
/// Keyboard: Turn off the outer Scaffold `resizeToAvoidBottomInset` (the subpage Scaffold in the
/// child itself will shrink according to viewInsets; turning on both layers will cause the content
/// to be shrunk twice).
class PersistentNavBarScope extends StatelessWidget {
  const PersistentNavBarScope({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    // "Navigation Bar Permanent" master switch + "Show Navigation Bar" master switch: When the latter is turned off, there will be no 4-tab on the homepage.
    // The resident bar should not appear alone (otherwise "Turn off the navigation bar" will be useless on the subpage).
    final persistent = context.select<FileManagerProvider, bool>(
      (p) => p.persistentTabBar,
    );
    final navEnabled = context.select<FileManagerProvider, bool>(
      (p) => p.bottomNavBarEnabled,
    );
    if (!persistent || !navEnabled) return child;
    return Scaffold(
      // Consistent with the default background of each subpage Scaffold (no subpages explicitly set backgroundColor,
      // Dropped into the theme's scaffoldBackgroundColor; AMOLED is itself solid black when turned on).
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      resizeToAvoidBottomInset: false,
      bottomNavigationBar: Z3nF113BottomNavBar(
        // Highlight semantics: These pages all belong to the "Settings" section - Highlight Settings tab
        // (activeBottomSlot=-1 → presence judgment is based on currentIndex).
        currentIndex: kZ3nF113SettingsTabIndex,
        activeBottomSlot: -1,
        onSwitchTab: HomeScreen.requestCrossRouteTabSwitch,
        onOpenSlotEntry: HomeScreen.requestCrossRouteSlotEntry,
        // Long press to replace the slot is only available in the bottom bar of the homepage (see Z3nF113BottomNavBar.onSlotLongPress).
      ),
      body: child,
    );
  }
}
