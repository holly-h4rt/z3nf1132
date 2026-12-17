import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/icon_fonts/broken_icons.dart';
import '../../models/network_connection_model.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/preferences_service.dart';
import '../../services/network_connections_service.dart';
import '../../services/remote/smart_fallback_client.dart';
import 'liquid_bottom_bar.dart';
import 'quick_categories_grid.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

/// The sequence number of the "Settings" tab in IndexedStack on the homepage (0 Category / 1 Browse
/// / 2 Transfer / 3 Settings).
///
/// The bottom bar is the only custom rendering method for the tab bar: this sequence number is used
/// in the slot mapping built-in "Settings" page, and in the permanent bottom bar
/// ([PersistentNavBarScope]) to highlight the "Settings" tab on the settings subpage. Put it here
/// instead of home_screen to avoid the page's reverse dependence on widgets to form a circular
/// import; home_screen's `_settingsTabIndex` directly references this constant, and both sides will
/// never drift.
const int kZ3nF113SettingsTabIndex = 3;

/// **Reusable construction** of the 4-tab (liquid capsule bottom bar) at the bottom of the home
/// page.
///
/// It was originally inlined in `_buildBottomTabs` of home_screen. After the reorganization of
/// settings, "persistentTabBar" needs to render the same bar on full-screen routes such as setting
/// subpages, so it is extracted as a public component:
///
/// · Component cohesion: slot analysis (built-in page/recent/toolbox/custom shortcut),
/// "Hide navigation bar label" subscription, bottom bar opacity subscription, capsule style and SafeArea——
/// Any host will get the exact same bottom bar as the home page;
/// · Host retention: highlight status ([currentIndex] / [activeBottomSlot]) and actions
/// (Cut page/open slot entrance/long press to replace slot) Delegated via callback - slot page stack,
/// IndexedStack page switching and other states are owned by the host, and the component does not make any navigation decisions;
/// · Home page reuse: HomeScreen passes its own status and existing methods in place, with zero change in behavior.
///
/// [currentIndex] The current built-in tab sequence number (use [activeBottomSlot] for judgment
/// when there is no built-in page highlighting); [activeBottomSlot] The currently highlighted
/// custom slot number, -1 = None (built-in page highlighting). [atTop] When this column is hung in
/// the top bar slot (navigation bar position = top), it does not occupy the bottom safe area;
/// [attachedTop] When it is integrated with the browsing page operation bar, the top corner is
/// closed (only used on the homepage).
class Z3nF113BottomNavBar extends StatelessWidget {
  const Z3nF113BottomNavBar({
    super.key,
    required this.currentIndex,
    required this.activeBottomSlot,
    this.atTop = false,
    this.attachedTop = false,
    required this.onSwitchTab,
    required this.onOpenSlotEntry,
    this.onSlotLongPress,
  });

  final int currentIndex;
  final int activeBottomSlot;
  final bool atTop;
  final bool attachedTop;

  /// Click on the **built-in tab** (or the built-in page hosted by the slot): host switch
  /// IndexedStack.
  final ValueChanged<int> onSwitchTab;

  /// Click **Custom slot tab** (Recent/Toolbox/Category Entry/Shortcut, etc.): The host opens the
  /// corresponding entrance (in-shell page or cut page).
  final ValueChanged<int> onOpenSlotEntry;

  /// Long press the slot to replace the entrance. null (resident bottom bar scenario) = does not
  /// respond to long press - the configuration after long press replacement only refreshes the
  /// bottom bar of the home page itself. Cross-routing scenarios will cause the status of the home
  /// page and the resident bar to be out of sync, so the resident bar does not provide this entry
  /// (long press on the bottom bar of the home page is still available).
  final ValueChanged<int>? onSlotLongPress;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    // "Hide navigation bar label": When turned on, the tab only renders icons and does not render text labels.
    // (This switch was invalidated when the bottom bar was restructured into LiquidBottomBar - itemBuilder was not consumed before.
    // this state. Use select to subscribe, and the switch triggers the reconstruction of the bottom bar; built-in tabs and custom slots
    // All tabs use itemBuilder, and one judgment covers everything.)
    final hideNavLabels =
        context.select<FileManagerProvider, bool>((p) => p.hideNavLabels);
    // The bottom column slot (visibility/entry configuration) exists on disk and is not in the provider field;
    // Only a dedicated version number will be sent after selecting or closing the slot. You must subscribe to it here, otherwise HomeScreen
    // The fine-grained select on the bottom bar does not cover slot changes, and the navigation bar will not be refreshed immediately.
    context.select<FileManagerProvider, int>((p) => p.bottomTabSlotsVersion);
    final slot0 = _resolveTabSlot(
      context,
      0,
      defaultIcon: Broken.category,
      defaultLabel: l10n.cat_quick_categories,
      defaultIndex: 0,
    );
    final slot1 = _resolveTabSlot(
      context,
      1,
      defaultIcon: Broken.folder,
      defaultLabel: l10n.ui_file,
      defaultIndex: 1,
    );
    final slot2 = _resolveTabSlot(
      context,
      2,
      defaultIcon: Broken.link,
      defaultLabel: l10n.ui_transfers,
      defaultIndex: 2,
    );
    final slot3 = _resolveTabSlot(
      context,
      3,
      defaultIcon: Broken.clock,
      defaultLabel: l10n.cat_recent,
      defaultIndex: -1,
    );
    // Slot 5: Closed by default; defaults to "Toolbox" if not configured after opening.
    final slot4 = _resolveTabSlot(
      context,
      4,
      defaultIcon: Icons.home_repair_service,
      defaultLabel: l10n.cat_toolbox,
      defaultIndex: -1,
    );
    // Only put the **open** slots into the tab column: the itemCount will change dynamically,
    // The configuration of the closed slot remains in the storage (reselecting the page will restore it).
    final tabData = <List<Object>>[
      if (PreferencesService.getBottomTabSlotEnabled(0)) slot0,
      if (PreferencesService.getBottomTabSlotEnabled(1)) slot1,
      if (PreferencesService.getBottomTabSlotEnabled(2)) slot2,
      if (PreferencesService.getBottomTabSlotEnabled(3)) slot3,
      if (PreferencesService.getBottomTabSlotEnabled(4)) slot4,
    ];
    // Cover: In extreme cases, when all 5 slots are closed, the first slot will be retained.
    // Avoid itemCount=0 triggering LiquidBottomBar's assert crash.
    if (tabData.isEmpty) tabData.add(slot0);

    // ── Liquid glass bottom rail ──────────────────────────────────────────────
    //
    // Styling and animation reference Kyant0/AndroidLiquidGlass's LiquidBottomTabs
    // (Ghost Downloader v4.4.0 is marked by assets/licenses/liquid-bottom-bar.txt
    // The source is the 2.0.0 catalog, adapted twice by BiliTools ui/liquidtabs/).
    //
    // The essential difference from the previous version "each tab has its own background color": **There is only one capsule indicator in the whole process**,
    // It slides with a spring between 4 slots, presses the bulge, and is stretched laterally/flattened vertically by the speed of movement.
    // The outer glass plate (translucent base + blur + stroke) has been removed according to user requirements (showGlassPlate:
    // false) - Only the capsule is left floating on the page background; the browsing page action bar is still an independent glass capsule.
    // See lib/ui/widgets/liquid_bottom_bar.dart for specific parameters and the division of labor in this document.
    //
    // The hit area is still an itemCount equally divided **stationary** area (does not move with the indicator) to avoid "you can click wherever the capsule slides".
    // The GestureDetector that is evoked by sliding up is on the outer layer of the host (home page), and the hit range is not affected.
    int selectedSlot = -1;
    for (var i = 0; i < tabData.length; i++) {
      final tab = tabData[i];
      final isSelected = (tab[3] as bool)
          ? activeBottomSlot == (tab[4] as int)
          : activeBottomSlot == -1 && currentIndex == (tab[2] as int);
      if (isSelected) {
        selectedSlot = i;
        break;
      }
    }

    return SafeArea(
      // Only when **actually falls on the bottom bar**, the height of the bottom gesture bar will be taken; when it is hung to the slot of the top bar, the height of the status bar will be taken instead.
      // On the contrary (hanging the top bar but eating the bottom) will step on the pitfalls of extendBody: body's padding.bottom
      // has been raised to the total height of the bottom column, SafeArea will pad this height under the capsule - one more strip at the top
      // Empty strips of the same color (users reported “an extra layer of background”).
      top: atTop,
      bottom: !atTop,
      child: Padding(
        // Top kLiquidNavTopGap Floating Gap: The capsule floats above the content.
        // The operation bar of the browsing page needs to close this gap to be "close to" the capsule (see DirectoryScreen).
        padding: const EdgeInsets.fromLTRB(
          16,
          kLiquidNavTopGap,
          16,
          kLiquidNavBottomGap,
        ),
        child: LiquidBottomBar(
          itemCount: tabData.length,
          selectedIndex: selectedSlot,
          // When combined with the browsing operation bar above, the top corners should be rounded into square corners (the two pieces should be left blank and close up and down.
          // When put together, it is a continuous container; still rounding will reveal a triangular gap on both sides).
          attachedTop: attachedTop,
          // Remove the outer glass bottom plate: only keep the sliding capsule indicator and tab content,
          // The look and feel is "a capsule sliding between 4 slots", and there is no longer the board that holds it.
          showGlassPlate: false,
          // Issue #42: The opacity of the bottom bar is adjusted by the user in "Navigation Bar Settings".
          // `showGlassPlate:false` It is the solid bottom capsule (LiquidBarSurface) that is visible.
          // So this value must be passed all the way to it; turning it to 100% removes the background blur as well.
          opacity: context.select<FileManagerProvider, double>(
            (p) => p.navBarOpacityFor(Theme.of(context).brightness),
          ),
          onSelect: (i) {
            final tab = tabData[i];
            if (tab[3] as bool) {
              onOpenSlotEntry(tab[4] as int);
            } else {
              onSwitchTab(tab[2] as int);
            }
          },
          // Long press on any slot: You can replace the entry without entering the custom shortcut page (the permanent bottom bar is null).
          onLongPressItem: onSlotLongPress == null
              ? null
              : (i) => onSlotLongPress!(tabData[i][4] as int),
          itemBuilder: (context, i, selected) {
            final tab = tabData[i];
            // Dual routing remote connection slot: The 6th bit carries the connection model, and the routing / VPN badge is attached to the icon.
            final dualConn = tab.length > 5
                ? tab[5] as NetworkConnectionModel
                : null;
            return _buildTabItem(
              context,
              tab[0] as IconData,
              tab[1] as String,
              selected: selected,
              showLabel: !hideNavLabels,
              dualConn: dualConn,
            );
          },
        ),
      ),
    );
  }

  /// Analyze the display and click of bottom navigation slots 0-4: If not customized, return to the
  /// default built-in page, if customized, return to the corresponding entrance.
  ///
  /// Return `[icon, label, tabIndex, isCustomEntry, slot]`. This component is only responsible for
  /// **parsing and rendering**, and the click action is delegated to the host via [onSwitchTab] /
  /// [onOpenSlotEntry].
  List<Object> _resolveTabSlot(
    BuildContext context,
    int slot, {
    required IconData defaultIcon,
    required String defaultLabel,
    required int defaultIndex,
  }) {
    final cfg = PreferencesService.getBottomTabSlotConfig(slot);
    if (cfg == null) {
      // v3.4b2: The default slot 4 is changed from "Settings" to "Recent" (isCustomEntry goes to onOpenSlotEntry)
      if (slot == 3) {
        return [Broken.clock, L10n.of(context).cat_recent, -1, true, slot];
      }
      // The default "toolbox" for slot 5: isCustomEntry=true, click onOpenSlotEntry
      // Push the page into the shell (highlight the slot), which is consistent with other category entry pages.
      if (slot == 4) {
        return [
          Icons.home_repair_service,
          L10n.of(context).cat_toolbox,
          -1,
          true,
          slot,
        ];
      }
      return [defaultIcon, defaultLabel, defaultIndex, false, slot];
    }
    final type = cfg['type'];
    final key = cfg['key'];
    if (type == 'builtin') {
      switch (key) {
        case 'tab_categories':
          return [Broken.category, L10n.of(context).cat_quick_categories, 0, false, slot];
        case 'tab_files':
          return [Broken.folder, L10n.of(context).ui_file, 1, false, slot];
        case 'tab_settings':
          return [Broken.setting_2, L10n.of(context).cat_settings, kZ3nF113SettingsTabIndex, false, slot];
        case 'tab_recent':
          // Recent pages are navigated in the shell (consistent with the default slot3)
          return [Broken.clock, L10n.of(context).cat_recent, -1, true, slot];
        default:
          return [Broken.link, L10n.of(context).ui_transfers, 2, false, slot];
      }
    }
    // Issue #83: The connection saved in the Remote sidebar can be directly accessed, and the display name uses the name of the connection itself.
    if (type == 'remote') {
      for (final conn in NetworkConnectionsService.getConnections()) {
        if (conn.id == key) {
          // isCustomEntry=true → click onOpenSlotEntry, the host is responsible for opening the remote tab
          // No. 6: Dual routing connection additional model (issue #83), itemBuilder hangs accordingly
          // Routing / VPN status flag; ordinary single-endpoint connections do not contain this bit.
          return [
            Broken.cloud,
            conn.name,
            -1,
            true,
            slot,
            if (conn.hasDualHost) conn,
          ];
        }
      }
      return [defaultIcon, defaultLabel, defaultIndex, false, slot];
    }
    // custom_entry: Open the custom shortcut dialog (isCustomEntry=true → click to go onOpenSlotEntry)
    if (type == 'custom_entry') {
      return [
        Broken.edit_2,
        PreferencesService.getCustomEntryLabel() ??
            L10n.of(context).ui_show_custom_entry,
        -1,
        true,
        slot,
      ];
    }
    // category / shortcut: Rebuild the display and actions from all entries of the category page (same origin as the category page grid)
    final map = QuickCategoriesGrid.getAllCategoriesMap(
      context,
      Theme.of(context).brightness == Brightness.dark,
      onSwitchTab,
    );
    final entry = map[key];
    if (entry != null) {
      return [entry['icon'] as IconData, entry['label'] as String, -1, true, slot];
    }
    // Configuration failure (shortcut deleted, etc.): fall back to the default built-in page
    return [defaultIcon, defaultLabel, defaultIndex, false, slot];
  }

  /// Render only the **content** (icon + text) of the bottom slot.
  ///
  /// Clicks/long presses are uniformly taken over by [LiquidBottomBar], and the "bottom" of the
  /// selected state is taken care of by the sliding capsule indicator, so there is no longer a
  /// background color drawn here, nor is InkWell included - otherwise there will be a double bottom
  /// of "the capsule slides to A, and A itself pops up with a bottom".
  ///
  /// When [showLabel] is false ("Hide navigation bar label" is on), only the icon is rendered: the
  /// total height of the bottom bar is fixed (kLiquidBarHeight) and the content of each slot is
  /// vertically centered by Center. After the text is removed, the icon is automatically centered
  /// and the layout will not collapse.
  ///
  /// [dualConn] non-null = dual-route remote connection (issue #83): Icon outer package
  /// [_DualHostStatusIcon] displays the route (🟢direct / 🔵tunnel / 🟡probing pulse) with the system
  /// VPN icon.
  Widget _buildTabItem(
    BuildContext context,
    IconData icon,
    String label, {
    required bool selected,
    bool showLabel = true,
    NetworkConnectionModel? dualConn,
  }) {
    final theme = Theme.of(context);
    final idleColor = theme.colorScheme.onSurface.withValues(alpha: 0.55);
    Widget iconWidget = Icon(
      icon,
      size: 21,
      color: selected ? theme.colorScheme.primary : idleColor,
    );
    if (dualConn != null) {
      iconWidget = _DualHostStatusIcon(
        baseIcon: iconWidget,
        connection: dualConn,
      );
    }
    if (!showLabel) return iconWidget;
    return Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        iconWidget,
        const SizedBox(height: 2),
        Text(
          label,
          style: TextStyle(
            fontSize: 10.5,
            height: 1.05,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? theme.colorScheme.primary : idleColor,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
  }
}

/// Icon badge for dual routing connection (issue #83):
/// * 🟢 The green dot in the lower right corner = main road (local LAN direct connection);
/// * 🔵 Indigo dot in the lower right corner = backup route (fallback address / SOCKS5 tunnel);
/// * 🟡 Detecting = pulse breathing after two consecutive rounds of detection failed (to avoid false flashes during reloading);
/// * Small logo in the upper left corner `VPN` = System reports that there is activity VPN (ConnectivityManager
/// TRANSPORT_VPN), has nothing to do with the current NAS route, and only reminds you to pay attention to the speed limit before transmitting large traffic.
///
/// The polling interval depends on the connection configuration (default 5s, 1-60s adjustable); the
/// timer is completely stopped when the application returns to the background and pauses, and both
/// switches are turned off; the current detection is skipped when covered by full-screen routing.
class _DualHostStatusIcon extends StatefulWidget {
  final Widget baseIcon;
  final NetworkConnectionModel connection;

  const _DualHostStatusIcon({
    required this.baseIcon,
    required this.connection,
  });

  @override
  State<_DualHostStatusIcon> createState() => _DualHostStatusIconState();
}

class _DualHostStatusIconState extends State<_DualHostStatusIcon>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _pulseController;
  Timer? _recheckTimer;
  int _activeIntervalSec = -1;
  bool _isForeground = true;

  NetworkConnectionModel _latestConn() {
    return NetworkConnectionsService.getConnections()
            .where((c) => c.id == widget.connection.id)
            .firstOrNull ??
        widget.connection;
  }

  void _syncTimer() {
    final conn = _latestConn();
    if (!conn.hasDualHost ||
        (!conn.showRouteIndicator && !conn.showVpnIndicator) ||
        !_isForeground) {
      _recheckTimer?.cancel();
      _recheckTimer = null;
      _activeIntervalSec = -1;
      return;
    }
    final sec = conn.routePingIntervalSec.clamp(1, 60);
    if (_recheckTimer != null && _activeIntervalSec == sec) return;
    _recheckTimer?.cancel();
    _activeIntervalSec = sec;
    _recheckTimer = Timer.periodic(Duration(seconds: sec), (_) {
      if (!mounted || !_isForeground) return;
      // When it is covered by other full-screen routers, this detection will be skipped to save power and traffic.
      final isCurrentRoute = ModalRoute.of(context)?.isCurrent ?? true;
      if (!isCurrentRoute) return;
      final c = _latestConn();
      if (!c.showRouteIndicator && !c.showVpnIndicator) {
        _syncTimer();
        return;
      }
      DualHostRouteTracker.probeOnStartup(c);
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 750),
      lowerBound: 0.35,
      upperBound: 1.0,
    )..repeat(reverse: true);

    final c = _latestConn();
    if (c.showRouteIndicator) {
      DualHostRouteTracker.probeOnStartup(c);
    } else if (c.showVpnIndicator) {
      DualHostRouteTracker.refreshVpnStatus();
    }
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant _DualHostStatusIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isForeground = state == AppLifecycleState.resumed;
    if (_isForeground && mounted) {
      final c = _latestConn();
      if (c.showRouteIndicator) {
        DualHostRouteTracker.probeOnStartup(c);
      } else if (c.showVpnIndicator) {
        DualHostRouteTracker.refreshVpnStatus();
      }
    }
    _syncTimer();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _recheckTimer?.cancel();
    _pulseController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _latestConn();

    return ValueListenableBuilder<DualHostRouteState>(
      valueListenable: DualHostRouteTracker.notifierFor(c.id),
      builder: (context, state, child) {
        final isProbing = state == DualHostRouteState.probing;
        final isLan = state == DualHostRouteState.directLan;

        final badgeColor = isProbing
            ? const Color(0xFFF59E0B)
            : (isLan ? const Color(0xFF22C55E) : const Color(0xFF6366F1));
        final badgeIcon = isProbing
            ? Icons.sync_rounded
            : (isLan ? Icons.home_rounded : Icons.vpn_lock_rounded);

        final badge = Container(
          padding: const EdgeInsets.all(1.5),
          decoration: BoxDecoration(
            color: badgeColor,
            shape: BoxShape.circle,
            border: Border.all(
              color: Theme.of(context).scaffoldBackgroundColor,
              width: 1.2,
            ),
          ),
          child: Icon(badgeIcon, size: 9, color: Colors.white),
        );

        return ValueListenableBuilder<bool>(
          valueListenable: DualHostRouteTracker.vpnActiveNotifier,
          builder: (context, isVpn, _) {
            return Stack(
              clipBehavior: Clip.none,
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 5, bottom: 2),
                  child: widget.baseIcon,
                ),
                if (c.showVpnIndicator && isVpn)
                  Positioned(
                    left: -7,
                    top: -4,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 2.5,
                        vertical: 0.5,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0EA5E9),
                        borderRadius: BorderRadius.circular(3.5),
                        border: Border.all(
                          color: Theme.of(context).scaffoldBackgroundColor,
                          width: 1.0,
                        ),
                      ),
                      child: const Text(
                        'VPN',
                        style: TextStyle(
                          fontSize: 6.5,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                          height: 1.05,
                          letterSpacing: 0.2,
                        ),
                      ),
                    ),
                  ),
                if (c.showRouteIndicator)
                  Positioned(
                    right: -6,
                    bottom: -3,
                    child: isProbing
                        ? FadeTransition(opacity: _pulseController, child: badge)
                        : badge,
                  ),
              ],
            );
          },
        );
      },
    );
  }
}
