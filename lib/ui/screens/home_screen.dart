import '../../services/remote/smart_fallback_client.dart';
import 'dart:async';
import 'dart:io' show Platform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../../services/webdav_debug_log.dart';
import 'package:permission_handler/permission_handler.dart';
import '../../providers/file_manager_provider.dart';
import '../../models/network_connection_model.dart';
import '../../services/network_connections_service.dart';
import '../../services/remote_guard_service.dart';
import '../../providers/media_provider.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../widgets/quick_categories_grid.dart';
import '../widgets/circled_back_button.dart';
import '../widgets/liquid_bottom_bar.dart'
    show kLiquidBarHeight, kLiquidNavBottomGap, kLiquidNavTopGap;
import '../widgets/liquid_pressable.dart';
import '../widgets/shell_metrics_stable.dart';
import '../widgets/z3nf113_bottom_nav_bar.dart';
import 'all_recent_files_screen.dart';
import '../../services/preferences_service.dart';
import '../../services/build_trigger_counter.dart';
import '../../services/share_intent_service.dart';
import '../../services/startup_gate.dart';
import '../../services/intent_handler_service.dart';
import '../widgets/z3nf113_drawer.dart';
import '../widgets/favorites_sheet.dart';
import '../widgets/sort_modal.dart';
import 'directory_screen.dart';
import 'transfers_screen.dart';
import 'more_settings_screen.dart';
import 'toolbox_screen.dart';
import 'global_search_screen.dart';
import '../navigation/shell_navigator.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

class HomeScreen extends StatefulWidget {
  final VoidCallback toggleTheme;

  /// Current theme mode (follow system/light/dark): Press the top bar theme button to determine the
  /// icon and prompt. The three-state cycle is driven by the toggleTheme of main.dart. This
  /// component is only for display.
  final ThemeMode themeMode;
  const HomeScreen({
    super.key,
    required this.toggleTheme,
    required this.themeMode,
  });

  // ——Cross-routing tab switching request ("Navigation bar is resident in other pages")——
  //
  // The Persistent Bottom Bar (PersistentNavBarScope) falls into **Full Screen Routing** along with the reorganized subpages.
  // There is no IndexedStack for this page on it, and clicks on the bottom bar can only be forwarded to the host through the static notifier: in State
  // The listening callback first popUntil returns to the homepage root route, and then executes the existing page cutting/slot opening logic (see
  // _onPendingTabSwitch). Coding: 0-3 = built-in tab sequence number;
  // pendingSlotTabBase + slot number = custom slot tab; -1 = no request.
  static final ValueNotifier<int> pendingTabSwitch = ValueNotifier<int>(-1);
  static const int pendingSlotTabBase = 100;

  /// Click on the built-in tab in the permanent bottom bar (PersistentNavBarScope callback,
  /// transferred to the host across routes).
  static void requestCrossRouteTabSwitch(int tabIndex) {
    pendingTabSwitch.value = tabIndex;
  }

  /// Click the **custom slot tab** in the permanent bottom bar (PersistentNavBarScope callback,
  /// transferred to the host across routes).
  static void requestCrossRouteSlotEntry(int slot) {
    pendingTabSwitch.value = pendingSlotTabBase + slot;
  }

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  int _currentIndex = 0;
  // The currently highlighted "custom bottom slot" (the slot hosting the page, such as recent page/category entry page); -1 = None.
  // The highlighting of built-in tabs is determined by _currentIndex; the two are mutually exclusive - as long as _activeBottomSlot!= -1,
  // Built-in tabs are never highlighted (see _buildTabItem) to avoid two highlighted tabs appearing at the same time.
  int _activeBottomSlot = -1;
  // The page stack in the shell opened from the bottom slot (storage slot number): pushed to the stack when opened, popped from the stack when returned, and the highlight is always equal to the top of the stack
  // slot. It is used to give the highlight to B when "opening the page of slot B from the page of slot A", and then return the highlight to A after B exits.
  final List<int> _slotPageStack = <int>[];
  DateTime? _lastBackPressTime;
  bool _isRefreshing = false;
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  // Cache screen width and only update when size actually changes; build no longer reads MediaQuery,
  // Avoid frame-by-frame changes in viewInsets triggering the rebuilding of the entire home_screen when the keyboard is popped up.
  double _screenW = 0;
  // Two-finger slide detection
  final Map<int, Offset> _activePointers = {};
  Offset? _dualFingerStartCenter;
  // Single-finger swipe tracking (use Listener instead of GestureDetector to avoid gesture arena conflicts)
  Offset? _singleFingerStart;
  Offset? _singleFingerLast;
  DateTime? _singleFingerStartTime;
  DateTime? _singleFingerLastTime;
  // Did "file long press and drag" really occur during this gesture? v1.1.41 using fileDragInteracting
  // Tracking is cut off during the down phase, and this flag is set when any file item is pressed, resulting in
  // Normal sliding will never trigger page switching (most of the area of the browsing page is covered by file items). Change to drag only
  // Suppress it only after it actually starts, retaining protection against accidental touches and restoring sensitivity.
  bool _dragStartedDuringGesture = false;
  // Whether the embedded settings page (page 4) is in search mode. Nested PopScope's onPopInvoked will be **all**
  // Called, when the settings page handles return (exit search) in search, this page will also be called once - here is the basis
  // Give way, otherwise the prompt "Click again to exit" will pop up when exiting the search.
  bool _settingsSearching = false;
  // Whether the embedded settings page has been shown for the first time (lazy build). IndexedStack will build and layout **all** subpages,
  // The settings page has 75 cards, and there is also a watch FileManagerProvider in the build - as soon as you enter the App,
  // Once created, the first frame of the category page and every subsequent provider refresh will be calculated in vain. Created after first switching to page 4.
  bool _settingsTabBuilt = false;
  // Whether the browse page (page 2) has been displayed for the first time (lazy build). IndexedStack will build and layout
  // **All** subpages, and the browsing page is the heaviest page in the entire tree (tab bar + address bar + file list
  // + action bar + multi-select bar). Building it together at the moment of unlocking is equivalent to letting IME collapse the animation and
  // Thousands of widgets build/layout grab the same batch of frames - the actual test is "the keyboard slowly retracts".
  bool _browseTabBuilt = false;
  static const int _browseTabIndex = 1;
  // The query words and request sequence numbers injected by global search "Search in Settings": a change in the sequence number requires re-entering the settings page.
  // Search status (the user may have manually exited the search on the settings page, and the same result must be re-filtered again).
  String? _settingsTabQuery;
  int _settingsTabQueryId = 0;
  // Whether the function entry request listener has been registered (didChangeDependencies may be called multiple times).
  bool _featureRequestListenersAttached = false;
  // Provider reference: Use it to remove the listener when dispose (it is not appropriate to use context.read at that time).
  FileManagerProvider? _fmRef;
  static const double _dualFingerSwipeThreshold = 30.0;
  // Single-finger page cutting threshold: minimum horizontal displacement / long displacement without speed threshold / minimum speed / edge protection
  static const double _swipeMinDistance = 64.0;
  static const double _swipeLongDistance = 110.0;
  static const double _swipeMinVelocity = 260.0;
  static const double _swipeEdgeGuard = 36.0;
  // The 1/2th slot (category/browse) of the bottom navigation is fixed as the sliding axis; the 2/3th slot can be customized in the shortcut page.
  // Replace any entry (long press the slot or select in the configuration area of this page). Sliding page cutting only retains the left drawer → Category → Browse → Right drawer:
  // Swipe left to Category → Browse, Browse → Right Drawer; swipe right to Browse → Category, Category → Left Drawer; click to enter the custom slot
  // (push page), does not participate in sliding.
  // The sequence number is uniquely defined in z3nf113_bottom_nav_bar.dart (bottom bar slot mapping and resident bottom bar highlighting are shared).
  static const int _settingsTabIndex = kZ3nF113SettingsTabIndex;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _currentIndex = context.read<FileManagerProvider>().defaultToBrowseScreen
        ? 1
        : 0;
    // By default, when stopping at the browsing page (the switch in the settings), it must be constructed as a frame, otherwise the first frame will be blank.
    _browseTabBuilt = _currentIndex == _browseTabIndex;
    // When the browsing operation bar is folded/expanded, the top corner of the 4-tab should be between the "square corner (integrated with the operation bar)" and
    // Switch between "rounded corners (capsule independently suspended)", and this page needs to transmit it to DirectoryScreen
    // Determine the rounded corners of the lower edge of the action bar - the two places must be changed at the same frame, so the monitor is placed here.
    DirectoryScreen.browseBarExpanded.addListener(_onBrowseBarExpandedChanged);
    // Persistent bottom bar cross-route switching request: Set the reorganized subpage (PersistentNavBarScope wrapper) to cover
    // When on the homepage, clicking on the bottom bar will return to this page for consumption through the static notifier (removed when dispose).
    HomeScreen.pendingTabSwitch.addListener(_onPendingTabSwitch);
    // External sharing (third-party "open with other applications"): main.dart only throws the original URI to the gate,
    // The homepage uses **its own context** to handle it - like this Navigator / provider / cut tab
    // The channels are all there, and the cold start will not "just stop at the category page".
    ShareIntentGate.pending.addListener(_onPendingShareIntent);
    RemoteShortcutGate.pending.addListener(_onPendingRemoteShortcut);
    if (RemoteShortcutGate.pending.value != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _onPendingRemoteShortcut());
    }
    if (ShareIntentGate.pending.value != null) {
      // Cold start: The gate is set before the home page is mounted (it is the home page’s turn after the permission gate/application lock),
      // It is consumed immediately after the mounting is completed, and the user does not need to trigger any operations.
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _onPendingShareIntent(),
      );
    }
    // Application-level one-time initialization (restore tabs/detect storage volumes/load first directory) was originally hung on
    // DirectoryScreen.initState inside. After the browsing page is changed to lazy construction, it may not be created, but
    // `FileManagerProvider.init()` There is only one call point in the whole project, so it is moved up here.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        debugPrint('[Z3nF113] HomeScreen postFrame: enter');
        // Get the provider first: you need to cross await next, and you can't touch the context again.
        final fileManager = context.read<FileManagerProvider>();
        final mediaProvider = context.read<MediaProvider>();
        debugPrint('[Z3nF113] HomeScreen postFrame: providers read ok');
        // ⚠️ manageExternalStorage is an exclusive permission for Android: if it is not supported on the desktop, it will throw
        // MissingPluginException/UnsupportedError, which was previously in the same space as init()
        // try block and was swallowed by catch(_), causing the desktop init() to never be executed ⇒ the homepage is blank.
        // Therefore: permission checking is only done on Android, isolated separately, init() must be performed unconditionally.
        var hasFullPermission = false;
        if (Platform.isAndroid) {
          try {
            hasFullPermission =
                await Permission.manageExternalStorage.isGranted;
          } catch (_) {}
        }
        // At the moment of cold start unlocking, let the input method finish first (see [StartupGate] for details): init() will be
        // Exhaustively enumerate the first directory, loadMedia() will scan all indexes, and IME collapse the animation to grab frames.
        // "After entering the password, I entered the category page and the keyboard slowly retracted."
        await StartupGate.instance.waitIfSettling();
        await StartupGate.instance.waitForColdStartIdle();
        if (!mounted) return;
        debugPrint(
          '[Z3nF113] HomeScreen postFrame: calling fileManager.init()',
        );
        await fileManager.init();
        _fileManagerReady = true;
        debugPrint('[Z3nF113] HomeScreen postFrame: init() done');
        // ⚠️ There is no storage permission gate on the desktop: loadMedia must be executed unconditionally (media/documents, etc.
        // Classified data relies entirely on file system scans it triggers). Android maintains original semantics - only
        // Only scan with "All File Management" permission to avoid scanning in vain when you don't have permission.
        if (hasFullPermission || !Platform.isAndroid) {
          mediaProvider.loadMedia();
        }
      } catch (_) {}
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Cache screen width. You must subscribe to MediaQuery.sizeOf by aspect:
    // The old MediaQuery.of(context) will subscribe to the entire MediaQueryData - Keyboard Insets
    // didChangeDependencies + build is triggered every frame during the animation, and the entire homepage
    // (All tabs + bottom bar in IndexedStack) Rebuilt with each frame; on devices with large storage and multiple files
    // It takes hundreds of milliseconds to reconstruct each frame, and the soft keyboard behaves like "slowly popping up like a slideshow."
    // sizeOf is only re-triggered when the window size actually changes (rotation/split screen).
    _screenW = MediaQuery.sizeOf(context).width;
    final fileManager = context.read<FileManagerProvider>();
    // Global search function entry request (search/refresh/sort/theme/custom shortcuts in settings):
    // Just register once and convert the request to the existing implementation on the homepage through the provider channel.
    _fmRef = fileManager;
    if (!_featureRequestListenersAttached) {
      _featureRequestListenersAttached = true;
      fileManager.settingsSearchRequestNotifier.addListener(
        _onSettingsSearchRequested,
      );
      fileManager.quickActionRequestNotifier.addListener(
        _onQuickActionRequested,
      );
    }
    // Check if you need to jump to the Browsing tab from the Settings page.
    // ⚠️ Don’t reset boolean here: ValueListenableBuilder That chain is the only one that consumes
    // The channel of the pending target directory (after reset here, when the build of this frame reads false, it becomes
    // "Cut the tab but the target directory is not loaded"). Only add one mandatory notification so that the listener will definitely be triggered.
    if (fileManager.navigateToBrowseTab) {
      fileManager.setNavigateToBrowseTab(true);
    }
  }

  @override
  void dispose() {
    DirectoryScreen.browseBarExpanded.removeListener(
      _onBrowseBarExpandedChanged,
    );
    HomeScreen.pendingTabSwitch.removeListener(_onPendingTabSwitch);
    ShareIntentGate.pending.removeListener(_onPendingShareIntent);
    RemoteShortcutGate.pending.removeListener(_onPendingRemoteShortcut);
    _fmRef?.settingsSearchRequestNotifier.removeListener(
      _onSettingsSearchRequested,
    );
    _fmRef?.quickActionRequestNotifier.removeListener(_onQuickActionRequested);
    WidgetsBinding.instance.removeObserver(this);
    // Media refresh delay timer for returning to the foreground (see didChangeAppLifecycleState).
    _resumeRefreshTimer?.cancel();
    _resumeRefreshTimer = null;
    super.dispose();
  }

  /// Browsing operation bar folding state change: only affects the **shape** of the 4-tab /
  /// operation bar. Just rebuild the homepage once (triggered only when the scroll direction is
  /// flipped, not frame by frame), and is determined uniformly by [_navBarAttached].
  void _onBrowseBarExpandedChanged() {
    if (mounted) setState(() {});
  }

  /// Check whether the action bar and 4-tab are "integrated into one piece" at the moment (the only
  /// determination of shape/stroke/spacing).
  ///
  /// It must be strictly aligned with "whether the 4-tab is at the bottom and whether the operation
  /// bar is displayed or not": the inner page of the shell is on top, the navigation bar is turned
  /// off, the navigation bar is placed on the top, the operation bar switch is turned off, and the
  /// operation bar is rolled to the fold by the list - these situations cannot be combined,
  /// otherwise there will be a "flat-top capsule" or gaps on both sides.
  bool _navBarAttached({
    required bool showFloatingAddButton,
    required bool bottomNavBarEnabled,
    required bool persistentTabBar,
    required bool showBottomActionBar,
  }) =>
      _currentIndex == 1 &&
      !ShellNavigator.hasPages &&
      DirectoryScreen.browseBarExpanded.value &&
      showFloatingAddButton &&
      bottomNavBarEnabled &&
      persistentTabBar &&
      showBottomActionBar;

  void _switchTab(int index) {
    // When there are pages in the shell (media category pages/recent pages, etc.), fold them first and then cut the page.
    // Avoid the misalignment of "the bottom column has been cut into tabs, and the content area is still parked in the shell page".
    if (ShellNavigator.hasPages) ShellNavigator.popAll();
    // Boundary protection: IndexedStack has 4 pages in total (category/file/transfer/settings), and out-of-border indexes are ignored directly.
    // Avoid IndexedStack index out-of-bounds crash.
    if (index < 0 || index > _settingsTabIndex) return;
    // Mark settings page active: Let IndexedStack replace the slot with a real settings page (lazy build).
    if (index == _settingsTabIndex) _settingsTabBuilt = true;
    // The same goes for the browsing page (lazy construction): it is only created when you first switch to it to avoid unlocking that frame.
    // Complete the entire page build/layout together, and collapse the animation to grab frames with IME.
    if (index == _browseTabIndex) _browseTabBuilt = true;
    if (_currentIndex == index) {
      // The same built-in page: You still need to clear the remaining highlighting of the "custom slot page" (the page in the shell has been closed by popAll above),
      // Otherwise, the built-in tabs and custom slots will be highlighted at the same time.
      if (_activeBottomSlot != -1 || _slotPageStack.isNotEmpty) {
        _slotPageStack.clear();
        setState(() => _activeBottomSlot = -1);
      }
      return;
    }
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    // Switch to the built-in page: clear the "slot page stack" and custom slot highlighting, and return the highlight to the built-in tab.
    _slotPageStack.clear();
    _activeBottomSlot = -1;
    setState(() => _currentIndex = index);
  }

  /// To consume the cross-route switching request that is resident in the bottom column: return to
  /// the homepage root route and then perform the switch.
  ///
  /// The request is issued by clicking on the bottom bar in PersistentNavBarScope (built-in tab →
  /// sequence number; custom slot → 100+slot number). First, popUntil closes all the full-screen
  /// routes on the homepage (setting up the reorganization page, etc.), and then uses the existing
  /// [_switchTab] / [_openBottomTabEntry] to ensure that the behavior of the built-in tabs and
  /// custom slot tabs is exactly the same as clicking on the bottom bar of the homepage.
  void _onPendingTabSwitch() {
    final code = HomeScreen.pendingTabSwitch.value;
    if (code < 0) return;
    // Reset first and then execute: Clicking the same target for the second time must be able to trigger again.
    // (ValueNotifier will not notify if the value is the same, and will only respond once if it is not reset).
    HomeScreen.pendingTabSwitch.value = -1;
    if (!mounted) return;
    // Collapse the full-screen routing above the homepage to reveal HomeScreen (the homepage is the root routing).
    Navigator.of(
      context,
      rootNavigator: true,
    ).popUntil((route) => route.isFirst);
    if (code >= HomeScreen.pendingSlotTabBase) {
      final slot = code - HomeScreen.pendingSlotTabBase;
      // The same ending as _switchTab: clear the page and slot highlights in the shell first, and then open the target slot.
      // (The built-in page slot configuration will be transferred to _switchTab; the page slot is opened in the home page and the inner page is highlighted.
      // Subsequent jumps to action/dialog portals are also completed in the context of the homepage.)
      if (ShellNavigator.hasPages) ShellNavigator.popAll();
      if (_activeBottomSlot != -1 || _slotPageStack.isNotEmpty) {
        _slotPageStack.clear();
        setState(() => _activeBottomSlot = -1);
      }
      _openBottomTabEntry(slot);
    } else {
      _switchTab(code);
    }
  }

  /// Consume external sharing (third-party "open with other applications").
  ///
  /// It is only processed here and must use the context of this page:
  /// · main.dart The navigatorKey context over there is the Navigator itself.
  /// `Navigator.of(it)` (non-root) cannot obtain NavigatorState, and the processing chain will be broken at
  /// popUntil (null pointer under release) - the compressed package is loaded into the browsing page, but the interface stops at
  /// Category pages, that’s why;
  /// · After this page is mounted, there is a "cut tab/locate directory" channel, and the page you should go to can only be reached after the sharing is processed.
  void _onPendingShareIntent() {
    final uri = ShareIntentGate.take();
    if (uri == null || !mounted) return;
    unawaited(IntentHandlerService.handleIncomingIntent(context, uri));
  }

  bool _fileManagerReady = false;

  void _onPendingRemoteShortcut() {
    final payload = RemoteShortcutGate.take();
    if (payload == null || !mounted) return;
    unawaited(_executeRemoteShortcut(payload));
  }

  Future<void> _executeRemoteShortcut(Map<String, String> payload) async {
    final query = (payload['connectionId'] ?? '').trim();
    if (query.isEmpty || !mounted) return;
    final customPath = (payload['remotePath'] ?? '').trim();

    await NetworkConnectionsService.init();
    final all = NetworkConnectionsService.getConnections();
    final conn = all.where((c) => c.id == query).firstOrNull ??
        all.where((c) => c.name.trim().toLowerCase() == query.toLowerCase()).firstOrNull;
    if (conn == null || !mounted) return;

    int waited = 0;
    while (!_fileManagerReady && waited < 4000 && mounted) {
      await Future.delayed(const Duration(milliseconds: 50));
      waited += 50;
    }
    if (!mounted) return;

    final normalizedPath = customPath.isNotEmpty
        ? (customPath.startsWith('/') ? customPath : '/$customPath')
        : '';

    final targetConn = normalizedPath.isNotEmpty
        ? NetworkConnectionModel(
            id: conn.id,
            name: conn.name,
            type: conn.type,
            host: conn.host,
            port: conn.port,
            username: conn.username,
            password: conn.password,
            rootPath: normalizedPath,
            protocol: conn.protocol,
            sshKeyPath: conn.sshKeyPath,
            sshKeyPassword: conn.sshKeyPassword,
            authMethod: conn.authMethod,
            proxyType: conn.proxyType,
            proxyHost: conn.proxyHost,
            proxyPort: conn.proxyPort,
            proxyUsername: conn.proxyUsername,
            proxyPassword: conn.proxyPassword,
            fallbackHost: conn.fallbackHost,
            fallbackPort: conn.fallbackPort,
            fallbackUseProxy: conn.fallbackUseProxy,
            showRouteIndicator: conn.showRouteIndicator,
            routePingIntervalSec: conn.routePingIntervalSec,
            showVpnIndicator: conn.showVpnIndicator,
          )
        : conn;

    final client = NetworkConnectionsService.buildRemoteClient(targetConn);
    try {
      await client.connect();
      if (!mounted) return;
      await context.read<FileManagerProvider>().openRemoteTab(client, targetConn);
      if (mounted) _switchTab(1);
    } catch (e) {
      try { await client.disconnect(); } catch (_) {}
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context)
                .remote_shortcut_open_failed(conn.name, e.toString())),
          ),
        );
      }
    }
  }

  /// Global search "Search in settings": Switch to the settings page and give it the query word to
  /// filter the display.
  void _onSettingsSearchRequested() {
    if (!mounted) return;
    final provider = context.read<FileManagerProvider>();
    final query = provider.pendingSettingsQuery;
    if (query == null || query.isEmpty) return;
    setState(() {
      _settingsTabQuery = query;
      _settingsTabQueryId = provider.settingsSearchRequestId;
    });
    _switchTab(_settingsTabIndex);
  }

  /// When the global search hits an entry such as "Refresh/Sort/Dark Mode/Custom Shortcut" that
  /// depends on the status of the current browsing page, the existing implementation of this page
  /// will be reused (to avoid duplicating a logic in the search page).
  void _onQuickActionRequested() {
    if (!mounted) return;
    final provider = _fmRef;
    if (provider == null) return;
    switch (provider.pendingQuickAction) {
      case 'refresh':
        _handleRefresh();
        break;
      case 'sort':
        _switchTab(1);
        Future.delayed(const Duration(milliseconds: 300), () {
          if (!mounted) return;
          SortModal.show(context, provider);
        });
        break;
      case 'customize':
        _switchTab(0);
        Future.delayed(const Duration(milliseconds: 300), () {
          if (!mounted) return;
          QuickCategoriesGrid.showCustomizeDialog(
            context,
            (index) => _switchTab(index),
          );
        });
        break;
      case 'toggle_theme':
        widget.toggleTheme();
        break;
      default:
        break;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // ⚠️⚠️ **Media refresh back to the front desk must be delayed** (Fixed on 2026-11-27) ⚠️⚠️
      //
      // Real machine log (Huawei Enjoy e20) actual measurement:
      // `[tap] Frame dropped 1724ms (build 0ms, raster 6ms, vsync wait 1717ms,...)`
      // ⇒ After returning to the front desk, the UI thread is occupied for a full 1.7 seconds**; build 0ms / raster 6ms description
      // These 1.7 seconds are not in Flutter's build/raster at all, but in the media refresh link
      // Heavy work (MediaStore full query + category size statistics + full disk traversal) occupies the main isolate.
      // In those 1.7 seconds, the Android main thread does not dispatch MotionEvent and does not process the IME button.
      // ⇒ **When the user clicks any button or clicks any input box, he or she must click twice before responding**.
      //
      // The purpose of delay: The **first click** after the user switches back to the application must land on a completely idle interface.
      // You can't just hit this background refresh. Delay does not affect functionality - the purpose of refreshing is just to retrieve
      // Files that are modified in the background will be ignored after 1.2 seconds.
      _resumeRefreshTimer?.cancel();
      _resumeRefreshTimer = Timer(const Duration(milliseconds: 1200), () {
        _resumeRefreshTimer = null;
        if (!mounted) return;
        WebdavDebugLog.logAlways('[tap] Return to the foreground and trigger media background refresh');
        try {
          Permission.manageExternalStorage.isGranted.then((hasFullPermission) {
            if (hasFullPermission) {
              try {
                context.read<MediaProvider>().refreshMediaBackground();
              } catch (_) {}
            }
          });
        } catch (_) {}
      });
      // When returning to the front desk, do a physical examination of the current remote session: the underlying socket is often
      // System/server recycling (Dart side still thinks it is connected), if the user returns for the first time without physical examination
      // The operation will inevitably fail and you can only exit the connection and re-enter. fire-and-forget has built-in timeout.
      try {
        unawaited(
          context.read<FileManagerProvider>().checkActiveRemoteSession(),
        );
      } catch (_) {}
    }
  }

  /// Media refresh delay timer for returning to the foreground (see [didChangeAppLifecycleState]).
  Timer? _resumeRefreshTimer;

  Future<void> _handleRefresh() async {
    if (_isRefreshing) return;
    _isRefreshing = true;
    try {
      await Future.wait([
        context.read<FileManagerProvider>().updateStorageSpace(),
        context.read<MediaProvider>().loadMedia(forceRefresh: true),
      ]);
    } catch (_) {
    } finally {
      if (mounted) {
        _isRefreshing = false;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).msge109d1ea),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 1),
          ),
        );
      }
    }
  }

  void _handleBackPress(BuildContext context) {
    final now = DateTime.now();
    if (_lastBackPressTime != null &&
        now.difference(_lastBackPressTime!) < const Duration(seconds: 2)) {
      _lastBackPressTime = null;
      SystemNavigator.pop();
    } else {
      _lastBackPressTime = now;
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            L10n.of(context).msg05cea075,
            style: TextStyle(fontSize: 14),
          ),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    // Diagnostic Count (2026-11-27): See services/build_trigger_counter.dart.
    BuildTriggerCounter.homePageBuilds++;
    // ⚠️ This **must** be `context.select` not `context.watch` (fixed 2026-11-27).
    //
    // There are 185 notifyListeners() in FileManagerProvider, and `context.watch` will make
    // **Every** notification rebuilds the entire HomeScreen (Scaffold + drawer + bottom bar + body).
    // The **layout** of the home page really depends on the following 4 Boolean quantities; the rest of the provider status is determined by each page
    // Own context.watch / Consumer subscription (the two Consumers in the body are still subscribed
    // Full provider, behavior unchanged).
    //
    // The old writing method allows changes such as "selected files" and "what's in the clipboard" that have nothing to do with the homepage layout.
    // You can also re-run the build of the entire home page - the actual build time measured in the real machine log is 56ms.
    final navState = context
        .select<
          FileManagerProvider,
          ({
            bool showFloatingAddButton,
            bool bottomNavBarEnabled,
            bool persistentTabBar,
            bool showBottomActionBar,
          })
        >(
          (fm) => (
            showFloatingAddButton: fm.showFloatingAddButton,
            bottomNavBarEnabled: fm.bottomNavBarEnabled,
            persistentTabBar: fm.persistentTabBar,
            showBottomActionBar: fm.showBottomActionBar,
          ),
        );
    // The only judgment of "whether the bottom console is integrated into one piece" is: the top corner of the 4-tab and the lower edge of the operation bar on this page
    // The rounded corners/strokes are all taken from here to ensure consistency in the same frame (one frame will be wrong if calculated once).
    final navAttached = _navBarAttached(
      showFloatingAddButton: navState.showFloatingAddButton,
      bottomNavBarEnabled: navState.bottomNavBarEnabled,
      persistentTabBar: navState.persistentTabBar,
      showBottomActionBar: navState.showBottomActionBar,
    );
    // Return within the browsing page (return to the previous level / remote root → local root) is controlled by the internal directory_screen /
    // Pane_browser's PopScope is handled with provider.goBack; the home layer will never pop up here
    // routing, otherwise it will jump directly to the category page. Returns to non-browsing tabs such as category pages still go through onPopInvoked below.
    return PopScope(
      // Route return is prohibited in the editing path state. Leave it to onPopInvoked below to cancel editing and stay on the browsing page.
      canPop: false,
      onPopInvoked: (didPop) {
        if (didPop) return;
        // Pages in the shell (media category pages/recent pages, etc.) take priority: the return key first closes the pages in the shell.
        // Instead of directly switching tabs or exiting the app.
        if (ShellNavigator.hasPages) {
          ShellNavigator.popOne();
          return;
        }
        // Close the drawer first when the drawer is open
        if (_scaffoldKey.currentState?.isDrawerOpen ?? false) {
          _scaffoldKey.currentState?.closeDrawer();
          return;
        }
        // Close the right menu first when it is opened
        if (_scaffoldKey.currentState?.isEndDrawerOpen ?? false) {
          _scaffoldKey.currentState?.closeEndDrawer();
          return;
        }
        // In embedded settings page search: the return key is only used to exit the search (handled by the settings page's own PopScope),
        // This layer must give way, otherwise "Click again to exit" will pop up at the same time.
        if (_currentIndex == _settingsTabIndex && _settingsSearching) return;
        // When the browsing page path bar is in editing mode, the return key only exits editing and stays on the browsing page (no tab switching/no navigation)
        if (_currentIndex == 1 &&
            context.read<FileManagerProvider>().isPathEditing) {
          context.read<FileManagerProvider>().exitPathEditing();
          return;
        }
        // When the browsing page is selected, clear the selection instead of switching pages.
        if (_currentIndex == 1 &&
            context.read<FileManagerProvider>().isSelectionMode) {
          context.read<FileManagerProvider>().clearSelection();
          return;
        }
        if (_currentIndex == 1) {
          // The return of the browsing page (return to the previous level / remote root → local root / local root → category page) is performed internally
          // Directory_screen's PopScope and provider.goBack are processed uniformly. home layer
          // No more switching tabs or dialog routing here to avoid double PopScope overlay causing the return key to jump to
          // Category page. The drawer/editing state/selected state have been dealt with separately above.
          return;
        }
        // Return key processing for non-browsing tabs:
        // · Category page (home page, index 0) → triggers the "Click again to exit the application" prompt;
        // · Other tabs (Settings/Transfer/Built-in pages hosted by custom slots, etc.) → Return to the category page first,
        // Instead of exiting the application directly. Comply with the convention of bottom tab application: return to the homepage from any secondary page,
        // Only press return on the home page to exit.
        if (_currentIndex == 0) {
          _handleBackPress(context);
        } else {
          _switchTab(0);
        }
      },
      child: ShellMetricsStable(
        child: Scaffold(
          key: _scaffoldKey,
          // When the keyboard is popped up, the heavy interface behind it (file list/drawer) is no longer rearranged frame by frame to avoid "slideshow style"
          // Slow play and input lag. The dialog box (AlertDialog) comes with AnimatedPadding+viewInsets and moves up.
          // The same applies to the dialog at the bottom, and interaction is not affected.
          resizeToAvoidBottomInset: false,
          // The content extends behind the bottom bar (4-tab/browse action bar): the bottom bar is no longer a content-less strip
          // "Empty Belt", the list passes under the capsule and is visible in the blank space on both sides - eliminating the "bottom plate" look.
          // Scaffold will raise body's MediaQuery.padding.bottom to the total height of the bottom bar,
          // Each page can be left blank according to paddingOf(context).bottom so that it will not be permanently blocked.
          extendBody: true,
          drawer: Z3nF113Drawer(
            toggleTheme: widget.toggleTheme,
            onNavigateTab: (index) => _switchTab(index),
            width: _screenW * 0.675,
            // The "Favorites" item in the left drawer: close the drawer first, and then open the bottom panel after the closing animation is completed.
            onOpenFavorites: _openFavoritesFromDrawer,
          ),
          // The right drawer (endDrawer) has been offline: the favorites have been changed to the bottom half-screen panel. The entrance is
          // "Favorites" item in the left drawer / Slide up the bottom navigation bar (when the navigation bar is open) /
          // Swipe up the operation bar at the bottom of the browsing page and click FavoritesSheet.show.
          // Subscribe to two sources of "Should the navigation bar be hidden?":
          // 1) childSelectionMode - When entering multi-selection on media category pages, let the page's own operation bar stick to the bottom.
          // (rather than stacked on top of the 4-tab);
          // 2) childImmersive - the immersive state where the video control bar/picture operation button is hidden,
          // Retract the entire bar to give the screen to the content, and then display it again when the control bar is called up.
          bottomNavigationBar: ListenableBuilder(
            listenable: ShellNavigator.navBarHidden,
            builder: (_, __) =>
                _buildNavBottomBar(navState.showBottomActionBar, navAttached),
          ),
          body: ShellBody(
            // ⚠️ This is deliberately no longer the case for Consumer<FileManagerProvider> (fixed on 2026-11-27).
            //
            // The old way of writing makes FileManagerProvider **every time** notifyListeners() (this project has a total
            // 185), rebuild the entire body - that is, rebuild the top bar + all 4 tabs at the same time.
            // According to the real machine log, the actual build side takes 56ms (frame drop 402ms = build 56 + raster 328).
            //
            // There is only one build phase read in this layer of Consumer: showBottomActionBar in the top bar.
            // It has been fetched (navState.showBottomActionBar) in context.select above.
            // The rest of the access to provider is in **pointer callback/microtask**, which is a runtime call.
            // Just use context.read, no subscription required.
            //
            // Each tab is originally subscribed by itself (see the note-by-note at IndexedStack below for details), so remove it.
            // After this level of subscription, the refresh behavior remains completely unchanged, but interfaces unrelated to this change are no longer involved.
            child: Builder(
              builder: (context) {
                return Listener(
                  onPointerDown: (event) {
                    final fileProvider = context.read<FileManagerProvider>();
                    // Interaction in the address bar (breadcrumbs) or category grid does not trigger left and right sliding switching of the page:
                    // When the starting point falls on the breadcrumb/category icon, the inner Listener has set the corresponding flag first.
                    // This gesture tracking is skipped here (only the pointer is registered for normal cleanup during up).
                    // Note: fileDragInteracting is deliberately not intercepted here. This flag appears in any file entry
                    // It is set when pressed. If you return here, the slide falling on the file (most of the browsing pages
                    // area) will never be able to reach the starting point, which is manifested as "left and right sliding page failure/extremely insensitive".
                    // The real drag suppression moves down to the move/up stage and is judged by "whether drag really starts."
                    if (fileProvider.breadcrumbInteracting ||
                        fileProvider.categoryReorderInteracting ||
                        fileProvider.tabBarInteracting) {
                      _activePointers[event.pointer] = event.position;
                      return;
                    }
                    _activePointers[event.pointer] = event.position;
                    if (_activePointers.length == 1) {
                      // Start tracking with one finger
                      _dragStartedDuringGesture = false;
                      _singleFingerStart = event.position;
                      _singleFingerLast = event.position;
                      _singleFingerStartTime = DateTime.now();
                      _singleFingerLastTime = DateTime.now();
                    } else if (_activePointers.length == 2) {
                      // Start tracking with two fingers
                      _singleFingerStart = null;
                      _singleFingerLast = null;
                      final positions = _activePointers.values.toList();
                      _dualFingerStartCenter = Offset(
                        (positions[0].dx + positions[1].dx) / 2,
                        (positions[0].dy + positions[1].dy) / 2,
                      );
                    }
                  },
                  onPointerMove: (event) {
                    if (_activePointers.containsKey(event.pointer)) {
                      _activePointers[event.pointer] = event.position;
                    }
                    final fp = context.read<FileManagerProvider>();
                    // During drag-and-drop sorting of category pages: Abandon this single-finger sliding tracking to avoid accidentally touching the page.
                    if (fp.categoryReorderInteracting) {
                      _singleFingerStart = null;
                      _singleFingerLast = null;
                      return;
                    }
                    // After long-pressing and dragging the file to "really start": Abandon this sliding tracking. only
                    // fileDragInteracting is not enough - it is set when any file item is pressed,
                    // Normal sliding will be accidentally killed (the root cause of slow page switching in v1.1.41).
                    if (fp.isDragging) {
                      _dragStartedDuringGesture = true;
                      _singleFingerStart = null;
                      _singleFingerLast = null;
                      return;
                    }
                    if (_activePointers.length == 1 &&
                        _singleFingerLast != null) {
                      _singleFingerLast = event.position;
                      _singleFingerLastTime = DateTime.now();
                    }
                  },
                  onPointerUp: (event) {
                    // Two-finger swipe processing
                    if (_activePointers.length == 2 &&
                        _dualFingerStartCenter != null) {
                      final fileProvider = context.read<FileManagerProvider>();
                      if (fileProvider.enableDualFingerSwipe) {
                        final positions = _activePointers.values.toList();
                        final endCenter = Offset(
                          (positions[0].dx + positions[1].dx) / 2,
                          (positions[0].dy + positions[1].dy) / 2,
                        );
                        final deltaX =
                            endCenter.dx - _dualFingerStartCenter!.dx;
                        if (deltaX < -_dualFingerSwipeThreshold) {
                          // Swipe left: Category → Browse (sliding only has three states: Left Drawer → Category → Browse, Transfer/Settings
                          // Wait for custom slots not to participate in sliding). Swiping left on the browsing page does not work - the right drawer is offline.
                          // Favorites are now brought up by swiping up from the "bottom navigation bar/bottom operation bar of the browsing page".
                          if (_currentIndex < 1) {
                            _switchTab(_currentIndex + 1);
                          }
                        } else if (deltaX > _dualFingerSwipeThreshold) {
                          // Swipe right: the category page opens the left drawer, and the browsing page switches back to the category
                          if (_currentIndex == 0) {
                            _scaffoldKey.currentState?.openDrawer();
                          } else {
                            if (!fileProvider.isSelectionMode) {
                              _switchTab(0);
                              context
                                  .read<MediaProvider>()
                                  .refreshMediaBackground();
                            }
                          }
                        }
                      }
                    }
                    // Single-finger sliding processing (Listener level, not entering the gesture arena)
                    if (_activePointers.length == 1 &&
                        _singleFingerStart != null) {
                      final fileProvider = context.read<FileManagerProvider>();
                      // This gesture has actually dragged files / is dragging / sorting by category and dragging: no page cutting
                      if (_dragStartedDuringGesture ||
                          fileProvider.isDragging ||
                          fileProvider.categoryReorderInteracting) {
                        _singleFingerStart = null;
                        _singleFingerLast = null;
                      } else if (fileProvider.enableSingleFingerSwipe) {
                        // Use cached _screenW: calling MediaQuery.of in the event callback will also be registered
                        // The entire dependency (the element where didChangeDependencies is located) has the same consequences as above.
                        final screenWidth = _screenW;
                        final startX = _singleFingerStart!.dx;
                        // The edge of the screen is left to the system for return gestures and is not processed.
                        if (startX >= _swipeEdgeGuard &&
                            startX <= screenWidth - _swipeEdgeGuard) {
                          final endPos = _singleFingerLast ?? event.position;
                          final dx = endPos.dx - _singleFingerStart!.dx;
                          final dy = endPos.dy - _singleFingerStart!.dy;
                          // Obvious vertical scrolling without page cutting; provide 1.2 times diagonal tolerance to avoid diagonal strokes being swallowed
                          final horizontalDominant = dy.abs() <= dx.abs() * 1.2;
                          // Minimum horizontal displacement 64px (v1.1.41 is 80px, a bit slow)
                          if (horizontalDominant &&
                              dx.abs() >= _swipeMinDistance) {
                            // The speed is calculated based on the "entire gesture duration". v1.1.41 uses the "last
                            // "move to raise hand" interval, the speed will approach 0 after a brief pause before raising hand.
                            // As a result, it slides very far without cutting the page - this is the second major source of sluggishness.
                            final startT =
                                _singleFingerStartTime ?? DateTime.now();
                            final lastT =
                                _singleFingerLastTime ?? DateTime.now();
                            final totalMs = lastT
                                .difference(startT)
                                .inMilliseconds;
                            final velocity = totalMs > 0
                                ? (dx / totalMs) * 1000
                                : 0.0; // px/s
                            // Swipe quickly or swipe slowly (the speed threshold is ignored if the displacement is large enough)
                            if (velocity.abs() >= _swipeMinVelocity ||
                                dx.abs() >= _swipeLongDistance) {
                              if (dx < 0) {
                                // Swipe left: Category → Browse (sliding only has three states: left drawer → Category → Browse, transfer/
                                // Custom slots such as settings do not participate in sliding). Swiping left on the browsing page does not work.
                                if (_currentIndex < 1) {
                                  _switchTab(_currentIndex + 1);
                                }
                              } else {
                                // Swipe right: the category page opens the left drawer, and the browsing page switches back to the category
                                if (_currentIndex == 0) {
                                  _scaffoldKey.currentState?.openDrawer();
                                } else {
                                  if (!fileProvider.isSelectionMode) {
                                    _switchTab(0);
                                    context
                                        .read<MediaProvider>()
                                        .refreshMediaBackground();
                                  }
                                }
                              }
                            }
                          }
                        }
                      }
                    }
                    _activePointers.remove(event.pointer);
                    if (_activePointers.length < 2) {
                      _dualFingerStartCenter = null;
                    }
                    if (_activePointers.isEmpty) {
                      _singleFingerStart = null;
                      _singleFingerLast = null;
                      _singleFingerStartTime = null;
                      _dragStartedDuringGesture = false;
                      // Category drag and drop sorting is completed: the ability to slide left and right to switch pages is restored.
                      // It must be cleared after the home gesture is processed (including page cut determination), otherwise it will conflict with onReorderEnd
                      // Due to competition, the lift moment flag is false and is misjudged as "non-drag" to trigger a page cut.
                      context
                          .read<FileManagerProvider>()
                          .setCategoryReorderInteracting(false);
                    }
                  },
                  onPointerCancel: (event) {
                    _activePointers.remove(event.pointer);
                    if (_activePointers.length < 2) {
                      _dualFingerStartCenter = null;
                    }
                    if (_activePointers.isEmpty) {
                      _singleFingerStart = null;
                      _singleFingerLast = null;
                      _singleFingerStartTime = null;
                      _dragStartedDuringGesture = false;
                      // Category drag and drop sorting is completed: the ability to slide left and right to switch pages is restored.
                      // It must be cleared after the home gesture is processed (including page cut determination), otherwise it will conflict with onReorderEnd
                      // Due to competition, the lift moment flag is false and is misjudged as "non-drag" to trigger a page cut.
                      context
                          .read<FileManagerProvider>()
                          .setCategoryReorderInteracting(false);
                    }
                  },
                  child: Column(
                    children: [
                      ListenableBuilder(
                        listenable: ShellNavigator.navBarHidden,
                        builder: (_, __) =>
                            _buildNavTopBar(navState.showBottomActionBar),
                      ),
                      Expanded(
                        // ⚠️ This is deliberately no longer the case for Consumer<FileManagerProvider> (fixed on 2026-11-27).
                        //
                        // The old way of writing makes FileManagerProvider's **every time** notifyListeners() (185 in total)
                        // Rebuild the entire IndexedStack - that is, **rebuild all 4 tabs at the same time**
                        // (Category grid/Browse page file list/Transfer page/Settings page). Real machine log test
                        // The build side takes 56ms.
                        //
                        // And each tab has its own subscription:
                        // · DirectoryScreen.build → Consumer<FileManagerProvider>（directory_screen.dart:1549）
                        // · QuickCategoriesGrid → Consumer + watch（quick_categories_grid.dart:2430 / 3138，
                        // The latter annotation clearly states "Subscribe to the provider by itself and does not depend on whether the ancestors watch")
                        // · MoreSettingsScreen → context.watch（more_settings_screen.dart:196）
                        // · TransfersScreen → does not read FileManagerProvider at all
                        // So if you remove this layer of subscriptions, the refresh behavior of each tab will be **completely unchanged**, but it will no longer be involved.
                        // 3 additional tabs unrelated to this change.
                        child: Builder(
                          builder: (context) {
                            // Here we only take the instance for **runtime** calls (read pendingBrowsePath, etc. in microtask),
                            // No subscription - Subscriptions are left to their respective tabs.
                            final provider = context
                                .read<FileManagerProvider>();
                            return ValueListenableBuilder<bool>(
                              valueListenable:
                                  provider.navigateToBrowseTabNotifier,
                              builder: (context, shouldNavigate, __) {
                                if (shouldNavigate) {
                                  // Use microtask to ensure that you switch as soon as the current build completes.
                                  // Note: Execute regardless of whether you are currently browsing the tab - if you are already in the tab,
                                  // _switchTab(1) is no-op, but still consumes pending navigation (loading directory + highlighting),
                                  // Make the positioning behavior of any entry of "category page/recent page/browse page" completely consistent.
                                  scheduleMicrotask(() {
                                    if (mounted) {
                                      _switchTab(1);
                                      provider.setNavigateToBrowseTab(false);
                                      // Consume pending browsing navigation.
                                      // ⚠️ The loading of the pending directory must be put into addPostFrameCallback:
                                      // The browsing tab is constructed lazily and is triggered by _switchTab(1) when first entered.
                                      // DirectoryScreen is actually mounted during the reconstruction of this frame. If in microtask
                                      // Synchronize loadDirectory (zip:// virtual path, etc. asynchronous loading), directory
                                      // The timing of loading and browsing the first frame of the page overlaps - the loading is completed later than the first frame of the page
                                      // The remembered/default directory is still displayed, and the symptom is "I clicked on the compressed package but stopped at
                                      // "General Directory". postFrame ensures loading occurs on DirectoryScreen
                                      // After completing the first build, any entrance (category page/browse page/location)
                                      // The positioning behavior is consistent.
                                      // First get the value in the microtask and close the pending state (to prevent the residue from being followed up)
                                      // Navigation serial), postFrame is only responsible for executing loading (pure provider call,
                                      // Does not touch context; mounted only for defense).
                                      if (provider.pendingBrowsePath != null) {
                                        final targetPath =
                                            provider.pendingBrowsePath!;
                                        final highlightPaths =
                                            provider.pendingHighlightedPaths;
                                        provider.clearPendingBrowseNavigation();
                                        WidgetsBinding.instance
                                            .addPostFrameCallback((_) {
                                              if (!mounted) return;
                                              provider.loadDirectory(
                                                targetPath,
                                              );
                                              provider.setHighlightedPaths(
                                                highlightPaths,
                                              );
                                            });
                                      }
                                    }
                                  });
                                }
                                return IndexedStack(
                                  index: _currentIndex,
                                  children: [
                                    _buildHomeTab(),
                                    if (!_browseTabBuilt)
                                      const SizedBox.shrink()
                                    else
                                      DirectoryScreen(
                                        toggleTheme: widget.toggleTheme,
                                        onNavigateTab: (index) =>
                                            _switchTab(index),
                                        onOpenDrawer: () => _scaffoldKey
                                            .currentState
                                            ?.openDrawer(),
                                        onRefresh: () => _handleRefresh(),
                                        // IndexedStack will build all subpages, and the PopScope of the browsing page will also be registered to
                                        // This page is on the same route and is triggered by the return key; it must be told "Is it now
                                        // "Current display page", otherwise when pressing return on the category page, it will treat the return of the page in the shell as
                                        // Go back through the browsing page and go to _switchTab(0) → ShellNavigator.popAll(),
                                        // Directly clear the stack in the shell (return from the viewer but jump back to the category page).
                                        isActive: _currentIndex == 1,
                                        // When combined with the 4-tab, the action bar on this page only has its upper corners rounded and no bottom stroke.
                                        navBarAttached: navAttached,
                                      ),
                                    TransfersScreen(
                                      onNavigateTab: (index) =>
                                          _switchTab(index),
                                    ),
                                    // Page 4 "Settings": Inline rendering (no longer push full-screen routing).
                                    // Embedded=true will hide the return arrow and turn off the primary of Scaffold/AppBar
                                    // Status bar occupancy; onSearchActiveChanged is used for return key deduplication (see _settingsSearching).
                                    // Use placeholders when not first entering: avoid building/laying out these 75 cards on startup (lazy build).
                                    if (!_settingsTabBuilt)
                                      const SizedBox.shrink()
                                    else
                                      MoreSettingsScreen(
                                        embedded: true,
                                        // The query term and request sequence number injected by the global search "Search in Settings".
                                        initialQuery: _settingsTabQuery,
                                        searchRequestId: _settingsTabQueryId,
                                        onSearchActiveChanged: (v) =>
                                            _settingsSearching = v,
                                      ),
                                  ],
                                );
                              },
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  /// The connection/settings page is in "full screen display": these two pages are not file
  /// browsing pages, the top bar (drawer/search/tool button row of common functions) is completely
  /// hidden, and their sub-pages are aligned to the state when they enter full screen. Returning to
  /// the category page relies on the system return key (_currentIndex!= 0 → _switchTab(0)). The
  /// search/drawer is still available after returning to the category page.
  ///
  /// Note that only for the **Tool Button Row**: the visibility of the 4-tab (whether it falls on
  /// the top bar or the bottom bar) is still governed by the two rules of "Navigation Bar Master
  /// Switch + Navigation Bar Permanent on Other Pages" (see the remaining branches of
  /// _buildNav*Bar).
  bool get _fullScreenChromeHidden =>
      _currentIndex == 2 || _currentIndex == _settingsTabIndex;

  /// Full-screen header of the connection/settings page: circle return button (return to category
  /// page) + page title.
  ///
  /// The AppBar of the style alignment setting subpage: the title position and font size are set to
  /// the global [appBarTheme] titleTextStyle (20 / w600), and the return button is
  /// [CircledBackButton] with a round bottom - the naked IconButton in the setting subpage is still
  /// presented, and it is uniformly replaced with the same component. The head is hung in the top
  /// bar slot (or above the 4-tab), and the status bar safe area is eaten here by itself.
  Widget _buildFullScreenHeader() {
    final title = _currentIndex == _settingsTabIndex
        ? L10n.of(context).ui_personalize_settings
        : L10n.of(context).ui_transfers;
    final titleStyle =
        Theme.of(context).appBarTheme.titleTextStyle ??
        TextStyle(
          color: Theme.of(context).colorScheme.onSurface,
          fontSize: 20,
          fontWeight: FontWeight.w600,
        );
    return Padding(
      padding: EdgeInsets.only(top: MediaQuery.paddingOf(context).top),
      child: SizedBox(
        height: kToolbarHeight,
        child: Row(
          children: [
            CircledBackButton(onPressed: () => _switchTab(0)),
            const SizedBox(width: 8),
            Expanded(child: Text(title, style: titleStyle)),
            const SizedBox(width: 16),
          ],
        ),
      ),
    );
  }

  /// Top bar: Displays tool button row (Left Drawer/Global Search/Common Functions 5
  /// items/Settings) when position=bottom, displays 4-tab navigation when position=top.
  ///
  /// The "Navigation Bar" master switch only hides the **4-tab** - the tool button row is retained
  /// forever. It is the only entrance to operations such as drawer/search/refresh. The original
  /// implementation only pressed the bottom bar to determine the switch, so "Position = Top + Close
  /// Navigation Bar" would hide the row of tool buttons in the bottom bar and leave the 4-tab at
  /// the top. (Exception: the connection/settings page is shown in full screen and the tool button
  /// row is also hidden, see [_fullScreenChromeHidden].)
  Widget _buildNavTopBar(bool bottomTabs) {
    // atTop: This column falls in the top column slot - the bottom safe area cannot be occupied (the body is under extendBody
    // padding.bottom is equal to the total height of the bottom column. If you eat it, there will be an extra empty strip of the same color at the bottom of the column).
    if (bottomTabs) {
      // The connection/settings page is displayed in full screen: the entire tool button row is hidden and replaced with "circle return + page title"
      // Header (Style Alignment Settings subpage's AppBar, see [_buildFullScreenHeader]).
      if (_fullScreenChromeHidden) {
        return _buildFullScreenHeader();
      }
      return _buildTopBarRow(atTop: true);
    }
    // Multi-select action bar overlay 4-tab: Hide the top bar 4-tab in selection mode (long press for multi-select),
    // The behavior is consistent with the bottom bar; the local multi-select state of pages in the shell (media category pages, etc.) is the same.
    // ⚠️ This method is called by the builder closure of ListenableBuilder (build L702),
    // At this moment the HomeScreen element is no longer in the build ⇒ disable context.select (provider assertion will explode,
    // Windows debug red screen). Responsiveness is captured by the context.watch overall subscription on top of build().
    if (ShellNavigator.childSelectionMode.value ||
        ShellNavigator.childImmersive.value ||
        context.read<FileManagerProvider>().isSelectionMode) {
      return SizedBox(height: MediaQuery.paddingOf(context).top);
    }
    // 4-tab in the top bar: When closed, the entire bar is folded, leaving only the height of the status bar blank.
    // Prevent the following content from being suppressed by the status bar.
    if (!context.read<FileManagerProvider>().bottomNavBarEnabled) {
      return SizedBox(height: MediaQuery.paddingOf(context).top);
    }
    // When "Navigation bar stays on other pages" is turned off, all home tabs except the category page (index 0)
    // (Browse/Connect/Settings) As "Other Pages" do not display the navigation bar (4-tab), and deep /
    // The full-screen page is consistent and displayed in full screen; only the category page is always displayed (regardless of the permanent switch).
    if (_currentIndex != 0 &&
        !context.read<FileManagerProvider>().persistentTabBar) {
      // Connection/Settings page: 4-tab Hide ⇒ Only the full-screen header is placed at the top.
      if (_fullScreenChromeHidden) {
        return _buildFullScreenHeader();
      }
      return SizedBox(height: MediaQuery.paddingOf(context).top);
    }
    // 4-tab in the top bar + permanent opening: the connection/settings page will add a full-screen header below the 4-tab
    // (Return + Title), the category page remains as is.
    if (_fullScreenChromeHidden) {
      return Column(
        children: [_buildFullScreenHeader(), _buildBottomTabs(atTop: true)],
      );
    }
    return _buildBottomTabs(atTop: true);
  }

  /// The reserved height at the bottom of the category page grid: the total height of the bottom
  /// column capsule and the bottom inset of the body injected by Scaffold, whichever is greater** -
  /// models where the injection is effective will be left blank according to the injection value
  /// (no double superposition), and models where the injection is not effective (translucent bottom
  /// bar) will be left blank according to the explicit total height (no longer blocked).
  double _categoryGridBottomReserve(BuildContext context) {
    final mqBottom = MediaQuery.paddingOf(context).bottom;
    final gestureBar = MediaQuery.viewPaddingOf(context).bottom;
    final reserve =
        gestureBar + kLiquidNavTopGap + kLiquidBarHeight + kLiquidNavBottomGap;
    return mqBottom > reserve ? mqBottom : reserve;
  }

  /// Bottom bar: Swap with the top bar according to the "Navigation Bar Position" setting. When the
  /// navigation bar is turned on and the 4-tab falls on the bottom bar, the entire bar supports
  /// **swiping up** to evoke the favorites panel (a gesture that aligns MT/NP manager bookmarks).
  ///
  /// When the navigation bar is closed, ** no longer add the “transparent slide-up hot zone on the bottom” **: it falls exactly on the system gesture navigation
  /// In the bottom edge recognition area, if you swipe up, the system will snatch it away (actual test on a real machine: Favorites cannot be popped out, and the system may be accidentally touched.
  /// gesture). The favorites entry is therefore changed to:
  /// · Category page → Only keep the "Favorites" item in the left drawer;
  /// · Browse page → slide up the bottom operation bar (see DirectoryScreen._buildCollapsibleBrowseActionBar).
  /// Only leave the "system gesture bar height" blank here to prevent the browsing operation bar from being suppressed by the system gesture bar.
  Widget _buildNavBottomBar(bool bottomTabs, bool attachedTop) {
    // ⚠️ This method is called by the builder closure of ListenableBuilder (build L518),
    // At this moment the HomeScreen element is no longer in the build ⇒ disable context.select (provider assertion will explode,
    // Windows debug red screen). Responsiveness is captured by the context.watch overall subscription on top of build().
    final navEnabled = context.read<FileManagerProvider>().bottomNavBarEnabled;
    // Multi-select operation bar coverage 4-tab: Hide the entire bottom bar when any page enters selection mode (long press to select multiple selections)
    // (4-tab or tool button row), let the multi-select action bar of the page's own bottomNavigationBar fall to
    // At the very bottom of the screen, rather than hanging above the navigation bar.
    final selecting = context.read<FileManagerProvider>().isSelectionMode;
    if (selecting ||
        ShellNavigator.childSelectionMode.value ||
        ShellNavigator.childImmersive.value) {
      return SizedBox(height: MediaQuery.paddingOf(context).bottom);
    }
    // Position = top: 4-tab in the top bar, bottom bar fixed to tool button row. It is not affected by the main switch,
    // Otherwise "Close Navigation Bar" will hide the tool button row together (it has no second entry).
    if (!bottomTabs) {
      // The connection/settings page is displayed in full screen: the tool button row (currently hanging in the bottom bar slot) is also hidden entirely.
      // Only the height of the system gesture bar is left, aligned with the processing of the top bar slot.
      if (_fullScreenChromeHidden) {
        return SizedBox(height: MediaQuery.paddingOf(context).bottom);
      }
      final bar = _buildTopBarRow(atTop: false);
      if (!navEnabled) return bar;
      return GestureDetector(
        behavior: HitTestBehavior.translucent,
        onVerticalDragEnd: _handleSwipeUpForFavorites,
        child: bar,
      );
    }
    if (!navEnabled) {
      return SizedBox(height: MediaQuery.paddingOf(context).bottom);
    }
    // When "Navigation bar stays on other pages" is turned off, all home tabs except the category page (index 0)
    // (Browse/Connect/Settings) As "Other Pages" do not display the navigation bar (4-tab), and deep /
    // The full-screen page is consistent and displayed in full screen; only the category page is always displayed (regardless of the permanent switch). These pages return to
    // The category page relies on return key logic (_currentIndex!= 0 → _switchTab(0)) and does not rely on the bottom bar to switch back.
    if (_currentIndex != 0 &&
        !context.read<FileManagerProvider>().persistentTabBar) {
      return SizedBox(height: MediaQuery.paddingOf(context).bottom);
    }
    // The operation bar and 4-tab of the browsing page are combined into a whole "bottom console": the operation bar is composed of DirectoryScreen
    // Add a section of "Total height of this column − kLiquidNavTopGap" in your own bottomNavigationBar, top it
    // **Zero spacing** directly above the capsule; both sides switch to rounded corners in the same frame (the top corner of this column is rounded, and the lower edge of the operation bar is straightened)
    // With the stroke, it is visually a whole that pops out from the bottom.
    final tabBar = _buildBottomTabs(attachedTop: attachedTop);
    // There is no longer any background color for the 4-tab slot.
    //
    // In order to eliminate the "extra brighter bottom plate on the left and right sides of the capsule", I painted the slots on the browsing page pure black to accommodate it.
    // DirectoryScreen; The price is that the 4-tab of the browsing page is darker than other tab pages (visible at a glance in dark mode),
    // Instead, it’s more like two sets of bottom bars. The root cause is the background color itself, not the slot: DirectoryScreen was pressed
    // `brightness == dark` unconditionally takes pure black, and the outer Scaffold uses
    // `theme.scaffoldBackgroundColor` (dark gray when AMOLED is not turned on).
    // Now the browser page background changes back to `scaffoldBackgroundColor` (AMOLED itself when the switch is turned on
    // Pure black, see AppTheme.getAmoledScaffoldBackground), the inner and outer layers are the same color:
    // · 4-tab falls on the same background color in **any** tab page;
    // · It is also used under the glass layer of the operation bar. Two pieces of translucent glass are stacked with the same background color → the result is exactly the same.
    return GestureDetector(
      // translucent: Does not intercept child hit testing, icons/labels can still be clicked normally.
      behavior: HitTestBehavior.translucent,
      onVerticalDragEnd: _handleSwipeUpForFavorites,
      child: tabBar,
    );
  }

  /// Swipe up on the bottom navigation bar to bring up favorites: only recognize "up" fast swipes -
  /// downward swipes and slow drags are not triggered, avoiding gestures that compete with tapping
  /// and horizontal page cutting. Issue #85: Users can turn off this gesture in the favorites
  /// description bar to avoid accidental touches in system gesture navigation.
  void _handleSwipeUpForFavorites(DragEndDetails details) {
    if (!PreferencesService.getSwipeUpToFavorites()) return;
    final velocity = details.primaryVelocity ?? 0;
    if (velocity < -260) _openFavoritesSheet();
  }

  /// Open the favorites from the left drawer: close the drawer first, and then pop up the panel
  /// after the closing animation is completed, otherwise the two animations of drawer closing and
  /// panel popping will overlap.
  void _openFavoritesFromDrawer() {
    _scaffoldKey.currentState?.closeDrawer();
    Future.delayed(const Duration(milliseconds: 220), () {
      if (!mounted) return;
      _openFavoritesSheet();
    });
  }

  /// Pop up the favorites panel (shared by the "Favorites" item in the left drawer/swipe up gesture
  /// on the bottom navigation bar).
  void _openFavoritesSheet() {
    if (!mounted) return;
    FavoritesSheet.show(
      context,
      provider: context.read<FileManagerProvider>(),
      onNavigateToBrowse: () => _switchTab(1),
    );
  }

  /// Top row of icons: Left drawer/Global search/5 commonly used functions
  /// (Refresh/Sort/Theme/Single and dual windows)/Settings. Only icons (compact buttons) are
  /// displayed, and the text is presented as tooltip.
  ///
  /// [atTop] Indicate whether this column is currently hung in the top bar or bottom column slot
  /// (the navigation bar position can be switched): · Top bar → only eats the height of the status
  /// bar; the height of the bottom bar is left blank by each page; · Bottom bar → only eats the
  /// height of the gesture bar, not the height of the status bar.
  Widget _buildTopBarRow({bool atTop = true}) {
    final theme = Theme.of(context);
    return Material(
      color: theme.appBarTheme.backgroundColor ?? theme.colorScheme.surface,
      elevation: 0,
      // ⚠️ The top column must be `bottom: false`: This column is located in the body of the outer Scaffold, and the body
      // `MediaQuery.padding.bottom` under `extendBody: true` has been raised to the bottom bar
      // Overall height (~80dp). SafeArea eats the bottom together by default, so the top bar Material will be in
      // Add an extra 80dp empty strip of the same color below the icon row - that's "an extra layer of background on the top".
      // Conversely, when hanging in the bottom bar slot, the height of the bottom gesture bar is affected.
      child: SafeArea(
        top: atTop,
        bottom: !atTop,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 48,
              // 2026-10-30: Three-stage layout - drawer attached to the left screen edge, settings attached to the right screen
              // Edge, middle function buttons are evenly distributed within Expanded (original spaceEvenly
              // Dividing the entire row equally results in too much white space on both sides).
              child: Row(
                children: [
                  // Drawer entrance: three horizontal lines icon (Broken.menu). Same set as other buttons on the top bar
                  // Style - broken line stroke glyph + theme highlight color of Broken icon set, no more self-drawing.
                  LiquidPressable(
                    pressScale: 1.12,
                    child: IconButton(
                      icon: Icon(Broken.menu, color: theme.colorScheme.primary),
                      onPressed: () => _scaffoldKey.currentState?.openDrawer(),
                    ),
                  ),
                  // Middle function button group: evenly distributed
                  Expanded(
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        // Global search: icon style, click to enter the global search page
                        IconButton(
                          icon: Icon(
                            Broken.search_normal,
                            color: theme.colorScheme.primary,
                          ),
                          tooltip: L10n.of(context).ui_global_search_hint,
                          onPressed: () {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => const GlobalSearchScreen(),
                              ),
                            );
                          },
                        ),
                        // Commonly used functions: sorting
                        IconButton(
                          icon: Icon(
                            Broken.filter_edit,
                            color: theme.colorScheme.primary,
                          ),
                          tooltip: L10n.of(context).msg97301f64,
                          onPressed: () {
                            _switchTab(1);
                            Future.delayed(
                              const Duration(milliseconds: 300),
                              () {
                                final provider = context
                                    .read<FileManagerProvider>();
                                SortModal.show(context, provider);
                              },
                            );
                          },
                        ),
                        // Commonly used functions: switch themes (three states: follow the system → light → dark → cycle)
                        // The icon shows the **current** mode: follow system=monitor, light=sun, dark=moon,
                        // Click to cycle through main.dart to the next state.
                        IconButton(
                          icon: Icon(switch (widget.themeMode) {
                            ThemeMode.system => Broken.monitor,
                            ThemeMode.light => Broken.sun_1,
                            ThemeMode.dark => Broken.moon,
                          }, color: theme.colorScheme.primary),
                          tooltip: switch (widget.themeMode) {
                            ThemeMode.system => L10n.of(
                              context,
                            ).ui_follow_system,
                            ThemeMode.light => L10n.of(context).msg8755e992,
                            ThemeMode.dark => L10n.of(context).ui_dark_mode,
                          },
                          onPressed: widget.toggleTheme,
                        ),
                        // Commonly used functions: single/dual window (semantics are "display switching target": single window mode → icon
                        // Number 2 + long press prompts "dual window"; dual window mode → number 1 + prompts "single window")
                        //
                        // ⚠️ Must use Broken icon font: other buttons on the top bar (Drawer / Search / Refresh /
                        // Sort / Theme / Settings) are all this "broken line stroke" style, replaced by Material
                        // The outline icon has a solid stroke and different rounded corners. You can tell at a glance that it is an outsider.
                        // Single/double windows use Broken.stop rounded square boxes (no middle vertical line) and are distinguished only by numbers.
                        //
                        // ⚠️ You must use Selector to subscribe to enableSplitScreen separately (fixed in 2026-12-03):
                        // This method is called by the builder closure of ListenableBuilder, HomeScreen's own
                        // The build only selects 4 layout booleans (see build()), excluding the split-screen state;
                        // The previous context.read only took the value but did not subscribe, resulting in the icon/tooltip after clicking on the browsing page
                        // Unchanged (only the category page happens to be refreshed with a full page rebuild). Selector lets this one
                        // The buttons are rebuilt independently when the split-screen state changes, and the top bar and four tabs are not involved.
                        Selector<FileManagerProvider, bool>(
                          selector: (_, fm) => fm.enableSplitScreen,
                          builder: (context, isDual, _) => IconButton(
                            // Single/double window: Superimpose a number logo on the base of the rounded square frame - single window displays "2",
                            // The double window displays "1", indicating the target mode that will be switched to after clicking. Pure graphics at 24dp
                            // The difference is almost indistinguishable, and the numbers are instantly legible without ruining the broken-line stroke style of the top bar.
                            icon: _SplitWindowBadge(
                              isDual: isDual,
                              color: theme.colorScheme.primary,
                              background:
                                  theme.appBarTheme.backgroundColor ??
                                  theme.colorScheme.surface,
                            ),
                            tooltip: isDual
                                ? L10n.of(context).ui_single_window
                                : L10n.of(context).ui_dual_window,
                            onPressed: () {
                              // Jump to the file browsing page before switching between single/dual windows, so that users can see the layout directly
                              // Change (refer to the sort button: _switchTab(1) to switch to the browse page).
                              _switchTab(1);
                              context
                                  .read<FileManagerProvider>()
                                  .toggleSplitScreen();
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                  // Settings (attached to the right edge of the screen): the rightmost space in the top bar (the location of the original favorites).
                  // The favorites have been moved out of the top bar and are now evoked by the "Favorites" item in the left drawer + the swipe up gesture
                  // (Swipe the bottom bar when the navigation bar is open, and slide the operation bar at the bottom of the page when the navigation bar is closed).
                  LiquidPressable(
                    pressScale: 1.12,
                    child: IconButton(
                      icon: Icon(
                        Broken.setting_2,
                        color: theme.colorScheme.primary,
                      ),
                      tooltip: L10n.of(context).ui_personalize_settings,
                      onPressed: () => _switchTab(_settingsTabIndex),
                    ),
                  ),
                ],
              ),
            ),
            Divider(
              height: 0.5,
              thickness: 0.5,
              color: theme.dividerColor.withValues(alpha: 0.08),
            ),
          ],
        ),
      ),
    );
  }

  /// Bottom navigation 4-tab (liquid capsule bottom bar): The construction has been extracted as a
  /// reusable component [Z3nF113BottomNavBar] - When setting the reorganized subpage to turn on
  /// "Navigation bar permanent in other pages", PersistentNavBarScope uses the same component to
  /// render the bottom bar that is exactly the same as the home page.
  ///
  /// This page retains only **status and actions**: highlighting is determined by [_currentIndex] /
  /// [_activeBottomSlot]. Click (page cutting/slot entry) and long press replacement follow the
  /// existing methods. After callback delegation - slot parsing, label visible and hidden
  /// subscription, and capsule style are all cohesive in the component, and the behavior is the
  /// same as before extraction. Sliding page cutting is decoupled from the bottom tab: Page 0/1 of
  /// IndexedStack is always the category page/browse page (sliding axis), and the sliding link is
  /// fixed to left drawer→category page→browse page, even if the bottom tab is replaced, it is
  /// always accessible.
  Widget _buildBottomTabs({bool atTop = false, bool attachedTop = false}) {
    return Z3nF113BottomNavBar(
      currentIndex: _currentIndex,
      activeBottomSlot: _activeBottomSlot,
      atTop: atTop,
      attachedTop: attachedTop,
      onSwitchTab: _switchTab,
      onOpenSlotEntry: _openBottomTabEntry,
      onSlotLongPress: _showBottomTabPicker,
    );
  }

  /// Open the **page** hosted by the bottom slot (recent page/category·quick entry page).
  ///
  /// The slot is first highlighted and pushed into the stack; after the page is exited, it is
  /// popped out of the stack and the highlight is returned to the top slot of the stack (cleared if
  /// the stack is empty). The purpose of using the stack is to ensure that only one slot is
  /// highlighted at any time: when opening the page of slot B from the page of slot A, A gives way
  /// to B; after B exits, the highlight returns to A.
  void _pushSlotPage(int slot, Widget Function() builder) {
    setState(() {
      _slotPageStack.add(slot);
      _activeBottomSlot = slot;
    });
    ShellNavigator.push<void>(
      context,
      MaterialPageRoute<void>(builder: (_) => builder()),
    ).then((_) {
      if (!mounted) return;
      setState(() {
        _slotPageStack.remove(slot);
        _activeBottomSlot = _slotPageStack.isEmpty ? -1 : _slotPageStack.last;
      });
    });
  }

  /// Open the customized bottom slot: built-in page cutter IndexedStack; the shortcut entry
  /// executes the same action as the category page grid.
  void _openBottomTabEntry(int slot) {
    final cfg = PreferencesService.getBottomTabSlotConfig(slot);
    if (cfg == null) {
      // Default slot: Slot 4 defaults to "latest" (replacement setting since v3.4b2)
      if (slot == 3) {
        // In-shell navigation on the "Recent" page: keep the 4-tabs at the bottom (the same as the category page entrance).
        _pushSlotPage(
          slot,
          () => AllRecentFilesScreen(onNavigateTab: (i) => _switchTab(i)),
        );
      }
      // The default "Toolbox" for slot 5: page in shell + highlight of occupied slot.
      if (slot == 4) {
        _pushSlotPage(slot, () => const ToolboxScreen());
      }
      return;
    }
    final type = cfg['type'];
    final key = cfg['key'];
    if (type == 'builtin') {
      // Built-in page: Just switch to IndexedStack, and the highlighting is determined by _currentIndex (slot highlighting is not occupied).
      switch (key) {
        case 'tab_categories':
          _switchTab(0);
          return;
        case 'tab_files':
          _switchTab(1);
          return;
        case 'tab_settings':
          _settingsTabBuilt = true;
          _switchTab(_settingsTabIndex);
          return;
        case 'tab_recent':
          // The recent page is navigated in the shell (consistent with the default slot3).
          _pushSlotPage(
            slot,
            () => AllRecentFilesScreen(onNavigateTab: (i) => _switchTab(i)),
          );
          return;
        default:
          _switchTab(2);
          return;
      }
    }
    // issue #83: The bottom column slot points directly to the save connection in the Remote sidebar.
    if (type == 'remote') {
      unawaited(_openRemoteSlotEntry(key));
      return;
    }
    if (type == 'custom_entry') {
      _switchTab(0);
      Future.delayed(const Duration(milliseconds: 300), () {
        QuickCategoriesGrid.showCustomizeDialog(context, (index) {
          if (!mounted) return;
          _switchTab(index);
        });
      });
      return;
    }
    final map = QuickCategoriesGrid.getAllCategoriesMap(
      context,
      Theme.of(context).brightness == Brightness.dark,
      (i) => _switchTab(i),
    );
    final entry = map[key];
    if (entry == null) return;
    // Page-type entrance (picture/video/compressed package, etc.): Open the page in the shell and highlight this slot.
    final pageBuilder = entry['pageBuilder'];
    if (pageBuilder is Widget Function()) {
      _pushSlotPage(slot, pageBuilder);
      return;
    }
    // Action-type entrance (system/storage jump browsing page, file/folder shortcut): does not occupy slot highlighting,
    // The final highlighting is determined by the action's own _switchTab / openFile to avoid double highlighting with the built-in tab.
    final action = entry['action'] as VoidCallback?;
    if (action != null) action();
  }

  /// Open the bottom bar slot pointing to the saved remote connection: the same security semantics
  /// as the drawer/network category page (RemoteGuard PIN verification → connection → open remote
  /// tab → switch to the browsing page).
  Future<void> _openRemoteSlotEntry(String? connectionId) async {
    NetworkConnectionModel? conn;
    for (final c in NetworkConnectionsService.getConnections()) {
      if (c.id == connectionId) {
        conn = c;
        break;
      }
    }
    if (conn == null) return; // Connection deleted: silently
    if (!await RemoteGuardService.guard(context)) return;
    final client = FileManagerProvider.createRemoteClient(conn);
    try {
      await client.connect();
      if (!mounted) return;
      await context.read<FileManagerProvider>().openRemoteTab(client, conn);
      if (mounted) _switchTab(1);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).e13(e)),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  /// Long press the selector in the bottom slot: You can replace any slot without entering the
  /// custom shortcut page.
  Future<void> _showBottomTabPicker(int slot) async {
    final current = PreferencesService.getBottomTabSlotConfig(slot);
    final cfg = await QuickCategoriesGrid.showBottomTabPicker(
      context,
      slot: slot,
      current: current,
    );
    if (cfg == null) return;
    if (cfg['type'] == 'disabled') {
      // Close: Only the slot is hidden, and the original configuration is retained (reselecting the page will restore the display).
      await PreferencesService.saveBottomTabSlotEnabled(slot, false);
    } else if (cfg['type'] == 'reset') {
      await PreferencesService.saveBottomTabSlotConfig(slot, null);
      // Restore the default and clear the custom value of the switch (1-4 is on by default, 5 is off by default).
      await PreferencesService.clearBottomTabSlotEnabled(slot);
    } else {
      await PreferencesService.saveBottomTabSlotConfig(slot, cfg);
      // Select a specific page = reopen the slot.
      await PreferencesService.saveBottomTabSlotEnabled(slot, true);
    }
    // setState only rebuilds HomeScreen; the bottom column is StatelessWidget and select does not contain slots
    // Configuration, you must issue an additional dedicated version number so that the bottom bar is also rebuilt (to get the latest slot visibility/entrance).
    if (mounted) {
      context.read<FileManagerProvider>().refreshBottomTabSlots();
      setState(() {});
    }
  }

  /// Category page (quick operation page): Category grid + customized shortcuts, top/bottom
  /// provided by HomeScreen.
  ///
  /// ⚠️ The `SingleChildScrollView` here is the **only** scrolling layer of the category page, and
  /// must be placed at a **height bounded** position (`LayoutBuilder`'s `constraints.maxHeight`).
  /// Pitfalls I've stepped on: `QuickCategoriesGrid` The top level is `Padding > Column`. If you
  /// put the scroll view inside it (an ordinary child of Column), it will get maxHeight=∞ ⇒ The
  /// height of the visual area is equal to the height of the content ⇒ **It will never scroll**,
  /// and the excess part is cut off (shown as "2 columns per row / after adding more custom
  /// shortcuts, the bottom card cannot be seen and cannot be pulled up"). Therefore, scrolling and
  /// "top breathing space" are all taken care of by this method. The grid only outputs a fixed
  /// proportion of the card row height based on the number of columns.
  ///
  /// Three-point agreement:
  /// ① There is no need to go to the "Minato" position with `initialScrollOffset` - starting from 0, leaving only 4dp breathing position at the top.
  /// Cards stick to the top bar (column changing/adding and subtracting shortcuts will no longer go astray);
  /// ② `ClampingScrollPhysics`: Android native feel, the content will not be drawn outside the visible area without rebound;
  /// ③ When the content is less than one screen, there is no scrollable area ⇒ It cannot be dragged at all and the card will not be pulled down.
  Widget _buildHomeTab() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final grid = QuickCategoriesGrid(
          onNavigateTab: (index) => _switchTab(index),
          showTitle: false,
        );
        // When the height is unbounded (extremely nested scenarios), scrolling is not applied to avoid unnecessary layout constraint conflicts.
        if (!constraints.hasBoundedHeight) return grid;
        // Pull down the category page to refresh the "dashboard" (storage space + count of each category):
        // AlwaysScrollableScrollPhysics ensures that the drop-down can be triggered even when the content does not fit into one screen.
        // Otherwise, the RefreshIndicator cannot wait for the overscroll notification and the pull-down will not respond.
        return RefreshIndicator(
          onRefresh: _handleRefresh,
          color: Theme.of(context).colorScheme.primary,
          backgroundColor: Theme.of(context).scaffoldBackgroundColor,
          child: SizedBox(
            height: constraints.maxHeight,
            child: SingleChildScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              // After extendBody, the bottom column is suspended above the content: the bottom blank must be ≥ the total height of the bottom column
              // (Gesture Bar + kLiquidNavTopGap + Capsule 64 + kLiquidNavBottomGap)
              // + Breathing space, otherwise the last row of categories would be covered by the capsule.
              // ⚠️ The old way of writing only pads `MediaQuery.paddingOf.bottom + 4`, the bet is
              // Scaffold will raise the bottom column height into the body's MediaQuery - the height should be raised in
              // Translucent bottom bar + does not take effect on some models, leaving only 4dp of white space, the last row of categories
              // Permanently obscured by capsule (user feedback 2026-10-30). Change to explicit reservation and take
              // The larger value of the two is compatible with the model in which the upgrade takes effect (to avoid double blanks).
              padding: EdgeInsets.only(
                top: 4,
                bottom: _categoryGridBottomReserve(context) + 12,
              ),
              child: grid,
            ),
          ),
        );
      },
    );
  }
}

/// Single/dual window switching button: rounded square bottom + digital logo (semantic meaning is
/// "display switching target").
///
/// Single/double windows use Broken.stop (single rounded square box, no middle vertical line):
/// Single window mode has a 2 in the center (click to switch to dual windows); dual window mode has
/// a 1 in the center (click to switch back to single window).
///
/// The numbers must have a stroke shadow of the same color as the top column: the strokes of the
/// box will pass through the numbers, and direct overlapping words will be cut by the lines.
class _SplitWindowBadge extends StatelessWidget {
  final bool isDual;
  final Color color;

  /// Top bar background color (used for digital strokes, must be consistent with the color behind
  /// the button).
  final Color background;

  const _SplitWindowBadge({
    required this.isDual,
    required this.color,
    required this.background,
  });

  @override
  Widget build(BuildContext context) {
    // Eight-way shading of the same color = trace a circle of background color around the number and cut off the box/vertical line pressed against the stroke.
    // Only doing four directions will leave burrs on the bevel corners.
    final outline = <Shadow>[
      for (final d in const [
        Offset(-1, 0),
        Offset(1, 0),
        Offset(0, -1),
        Offset(0, 1),
        Offset(-0.8, -0.8),
        Offset(0.8, -0.8),
        Offset(-0.8, 0.8),
        Offset(0.8, 0.8),
      ])
        Shadow(color: background, offset: d),
    ];
    return SizedBox(
      width: 24,
      height: 24,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // Single/double windows use Broken.stop (rounded rectangular outline): remove the middle vertical line of grid_4,
          // The two modes are basically the same and are only distinguished by the number in the middle (the same style as other broken line stroke buttons on the top bar).
          Icon(Broken.stop, size: 24, color: color),
          // The semantic is "display switching target": number 2 in single window mode (click to switch to dual windows),
          // The number 1 in dual-window mode (click to switch back to single window) is consistent with the target state copy of long-pressing the tooltip.
          Text(
            isDual ? '1' : '2',
            style: TextStyle(
              color: color,
              fontSize: 11,
              fontWeight: FontWeight.w800,
              height: 1.0,
              shadows: outline,
            ),
          ),
        ],
      ),
    );
  }
}
