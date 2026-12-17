import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/cupertino.dart';
import 'package:provider/provider.dart';
import 'package:path/path.dart' as p;
import '../../providers/file_manager_provider.dart';
import '../../models/file_filter_type.dart';
import '../../models/file_item_model.dart';
import '../../models/drag_payload.dart';
import '../widgets/file_item.dart';
import '../widgets/folder_item.dart';
import '../widgets/file_grid_item.dart';
import '../widgets/folder_grid_item.dart';
import '../widgets/drag_drop_handler.dart';
import '../widgets/file_action_dialogs.dart';
import 'app_clone_manager_screen.dart';
import '../../services/crypt/crypt.dart';
import 'crypt_mount_edit_screen.dart';
import 'vault_session_unlock_dialog.dart';
import '../widgets/drag_drop_action_dialog.dart';
import '../widgets/create_archive_dialog.dart';
import '../widgets/batch_rename_dialog.dart';
import '../widgets/selection_action_bar.dart';
import '../widgets/bulk_crypt_actions.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../core/file_name_validation.dart';
import '../../core/utils.dart';
import 'internal_file_picker_screen.dart';
import '../widgets/restricted_folder_banner.dart';
import '../widgets/directory_tab_bar.dart';
import '../../services/folder_share_service.dart';
import '../../services/preferences_service.dart';
import '../../services/build_trigger_counter.dart';
import '../widgets/pane_browser.dart';
import '../widgets/file_operation_progress_dialog.dart';
import '../../services/network_connections_service.dart';
import 'network_connection_wizard_screen.dart';
import '../../core/theme.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../widgets/crypt_progress_dialog.dart';
import '../widgets/clipboard_menu_sheet.dart';
import '../widgets/clipboard_fab.dart';
import '../widgets/cut_destination_sheet.dart';
import '../widgets/favorites_sheet.dart';
import '../widgets/liquid_glass_panel.dart' show kLiquidGlassBlurSigma;
import '../widgets/liquid_bottom_bar.dart'
    show kLiquidNavTopGap, LiquidBarSurface;


class DirectoryScreen extends StatefulWidget {
  final VoidCallback toggleTheme;
  final Function(int)? onNavigateTab;
  final VoidCallback? onRefresh;
  final VoidCallback? onOpenDrawer;

  /// Whether this page is the page currently displayed in HomeScreen's IndexedStack.
  ///
  /// ⚠️ It must be distinguished: IndexedStack will build **all** subpages, and their `PopScope`
  /// are registered on the same route to which HomeScreen belongs, and when Flutter processes the
  /// return key, it will **call all PopScope callbacks** in the route in sequence (`routes.dart` in
  /// `ModalRoute.onPopInvokedWithResult` traverses `_popEntries`). Therefore, when staying on the
  /// category page/settings page, the PopScope of this page will also be triggered. Without this
  /// gate, the "return to the page in the shell (media category page/picture, video, audio viewer)"
  /// will be mistaken for "back to the browsing page": when in the local root directory, go all the
  /// way to `onNavigateTab(0)` → `home_screen._switchTab(0)` → `ShellNavigator.popAll()`, and clear
  /// the entire stack in the shell at once - the symptom is "press return from the viewer but jump
  /// directly back to the category page". All non-currently displayed pages will be given way, and
  /// returns will be handled uniformly by home_screen.
  final bool isActive;

  /// Whether the bottom 4-tab is now "integrated into one piece" with the browsing action bar.
  ///
  /// It is passed in after unified judgment by HomeScreen (it also determines the top corner shape
  /// of the 4-tab), ensuring that the two columns will always have the same understanding of
  /// "spelling/not spelling" - sooner or later they will be one frame apart, and a gap of right
  /// angles + rounded corners will be exposed at the seam.
  ///
  /// When true, the operation bar on this page only has its upper corners rounded, without a bottom
  /// stroke, and is integrated with the 4-tab below.
  final bool navBarAttached;

  const DirectoryScreen({
    super.key,
    required this.toggleTheme,
    this.onNavigateTab,
    this.onRefresh,
    this.onOpenDrawer,
    this.isActive = true,
    this.navBarAttached = false,
  });

  /// Whether the browsing action bar is currently expanded (false when collapsed by list
  /// scrolling).
  ///
  /// The 4-tab bottom bar is not in the widget tree of this page (it belongs to the
  /// `bottomNavigationBar` of the outer Scaffold of HomeScreen), and cannot get the `setState` of
  /// this page. It can only be synchronized through this static channel: After the operation bar is
  /// folded, if the top corner of the bottom bar is still a square corner, a "flat-top capsule"
  /// will be exposed hanging below the list.
  static final ValueNotifier<bool> browseBarExpanded = ValueNotifier<bool>(true);

  /// The browse page file list is scrolling (issue #42 performance degradation switch).
  ///
  /// Static rather than instance fields: The same approach as [browseBarExpanded], the components
  /// of the bottom bar console (4-tab bottom bar rendered in HomeScreen) do not belong to the same
  /// State as the list on this page, and the scrolling state needs to be shared across components.
  /// The background of the frozen bottom bar glass layer is blurred during scrolling -
  /// BackdropFilter pressed on the scrolling list needs to save and recalculate the background
  /// frame by frame for its area. Overlaying with list rasterization on large directories/low-end
  /// machines will drop frames; it will be restored after scrolling is stopped. The background
  /// color/stroke is retained, but the glassy feeling of "revealing the blurred background" is
  /// temporarily lost, which is consistent with the system-level downgrade strategy of "pausing
  /// real-time blur when scrolling".
  static final ValueNotifier<bool> browseListScrolling = ValueNotifier(false);

  @override
  State<DirectoryScreen> createState() => _DirectoryScreenState();
}

class _DirectoryScreenState extends State<DirectoryScreen> {
  final ScrollController _scrollController = ScrollController();
  final ScrollController _breadcrumbController = ScrollController();
  final ScrollController _tabScrollController = ScrollController();
  final TextEditingController _pathEditController = TextEditingController();
  final FocusNode _pathFocusNode = FocusNode();
  final GlobalKey<EditableTextState> _pathTextFieldKey = GlobalKey<EditableTextState>();
  // Single-window clipboard capsule floating border: points to the file list content area (see the Expanded key in build).
  final GlobalKey _clipboardBoundaryKey = GlobalKey();
  bool _isEditingPath = false;
  // Whether the browsing action bar is visible (the list scrolling direction drives automatic folding/expanding)
  bool _browseBarVisible = true;
  // The "split screen" state from the last build. Reset the operation bar to expanded when switching from single window to dual window:
  // The folded state is only driven by the scrolling of the CustomScrollView of the single window. The list of the dual window is in the PaneBrowser.
  // If you happen to stop in the folded state when switching to a dual window, it will appear that "the operation bar under the dual window is not displayed."
  bool? _lastSplitScreen;
  // The "Fixed Action Bar" state in the last build: forced expansion once from off to on (issue #86).
  bool? _lastPinBrowseActionBar;
  // Accumulated displacement in the same direction (px) for folding/unfolding judgment: offsets jitter switching caused by finger micro-movement and elastic rebound.
  double _browseBarDragAccum = 0;

  @override
  void initState() {
    super.initState();
    // This page may be rebuilt (the old instance was destroyed), and the static notifier will retain the previous state.
    // Align it first to prevent the top corner of the bottom column from being inconsistent with the shape of the action bar on this page.
    DirectoryScreen.browseBarExpanded.value = _browseBarVisible;
    // Application-level initialization (`FileManagerProvider.init()`) has been moved up to HomeScreen:
    // This page is now built lazily and may not be created at the frame when it is unlocked, and init only has that one
    // call point. There is only "align once static state" left here.
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _breadcrumbController.dispose();
    _tabScrollController.dispose();
    _pathEditController.dispose();
    _pathFocusNode.dispose();
    super.dispose();
  }

  void _openFolder(FileManagerProvider provider, String path) {
    if (_scrollController.hasClients) {
      provider.saveScrollOffset(provider.currentPath, _scrollController.offset);
    }
    provider.loadDirectory(path).then((_) {
      if (_scrollController.hasClients) {
        final savedOffset = provider.getSavedScrollOffset(path);
        _scrollController.jumpTo(savedOffset);
      }
    });
  }

  /// Enter path editing mode: fill the input box with the current path and request focus
  void _startPathEditing(FileManagerProvider provider) {
    setState(() {
      _isEditingPath = true;
      _pathEditController.text = provider.currentPath;
      _pathEditController.selection = TextSelection.fromPosition(
        TextPosition(offset: _pathEditController.text.length),
      );
    });
    provider.setPathEditing(true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pathFocusNode.requestFocus();
    });
  }

  /// Submit path jump: read the input box path and navigate
  void _submitPathNavigation(FileManagerProvider provider) {
    final path = _pathEditController.text.trim();
    if (path.isEmpty) return;
    _pathFocusNode.unfocus();
    setState(() {
      _isEditingPath = false;
    });
    provider.setPathEditing(false);
    provider.loadDirectory(path);
  }

  /// Long press the path bar in editing mode: select the entire path address and pop up the
  /// system-level operation menu (copy/cut/delete/paste). System menus are provided by Flutter's
  /// TextSelectionControls, which are automatically multilingual with MaterialLocalizations.
  void _selectAllPath() {
    FocusScope.of(context).requestFocus(_pathFocusNode);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pathTextFieldKey.currentState?.selectAll(SelectionChangedCause.longPress);
    });
  }

  /// Build current path breadcrumb navigation (cascading)
  ///
  /// Use Row + negative margins to implement stacking to avoid the problem of missing segments or
  /// blank columns in some font/path combinations when manually calculating the width of Stack
  /// Positioned in the old implementation.
  Widget _buildPathBreadcrumb(BuildContext context, FileManagerProvider provider) {
    final theme = Theme.of(context);
    final currentPath = provider.currentPath;
    // Breadcrumb tags appear paired with corresponding "navigable paths".
    // The remote/remote encrypted directory must be in the form `remote://{connId}|{path}`: if split by '/',
    // You will get malformed paths such as '/remote:' and '/cryptremote:' - click on it or it will be swallowed silently.
    // Either it is mistakenly routed to the encrypted branch and the directory is listed with a garbage server path and hangs (page freezes).
    // See WORKLOG "Navigation freezes after remote encryption and decryption" fix.
    // Breadcrumb tags appear in pairs with "navigable paths" and are calculated uniformly by the provider's pure function:
    // - The remote/remote encrypted directory is in the form `remote://{connId}|{path}` (press '/' to split
    // '/remote:', '/cryptremote:' and other malformed paths → when you click on them, they will be swallowed or misrouted and hang);
    // - The **root of the remote connection may not be `/`** (WebDAV can be configured with the `/dav` subpath), and the connection root must be used.
    // Otherwise, the request for the root segment will be outside the connection range → and there will be no way to go back (user feedback: no response when clicking the breadcrumb dav).
    final bc = FileManagerProvider.breadcrumbPaths(
      currentPath: currentPath,
      isRemoteTab: provider.activeTab.isRemote,
      remoteRoot: provider.activeRootPath,
      connName: provider.activeTab.remoteConnection?.name ?? '',
      rootLabel: L10n.of(context).msgc2b9f4b9,
      // During the collision currentPath may be the ciphertext physical path (direct to plainNameClash),
      // labels are displayed using the decrypted virtual path; targets are still calculated by currentPath
      // (Navigation must take the physical path, and the virtual path will be short-circuited and hijacked by the plaintext directory with the same name).
      displayPath:
          provider.activeTab.isRemote ? null : provider.cryptDisplayPath(currentPath),
    );
    final labels = bc.labels;
    final targets = bc.targets;

    // Automatically scroll to the end
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_breadcrumbController.hasClients) {
        _breadcrumbController.animateTo(
          _breadcrumbController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });

    // overlap must be consistent with arrowWidth in _buildBreadcrumbItem (8.0),
    // In this way, the protrusion of the right arrow of the left item just fills the left depression of the right item, without any gaps or coverage.
    const overlap = 8.0;

    return Listener(
      // The horizontal sliding of breadcrumbs does not trigger the left and right switching of home pages: it is set instantly when pressed, and home skips this gesture tracking accordingly.
      onPointerDown: (_) => provider.setBreadcrumbInteracting(true),
      onPointerUp: (_) => provider.setBreadcrumbInteracting(false),
      onPointerCancel: (_) => provider.setBreadcrumbInteracting(false),
      child: SingleChildScrollView(
        controller: _breadcrumbController,
        scrollDirection: Axis.horizontal,
        child: Padding(
        // Leave space for the right arrow of the rightmost item to protrude to avoid being clipped by the ScrollView.
        padding: const EdgeInsets.only(right: overlap),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: List.generate(labels.length, (index) {
            final isFirst = index == 0;
            final isLast = index == labels.length - 1;
            final targetPath = targets[index];
            // Legal equivalent of negative margin: Negative margin trigger for Container `margin.isNonNegative`
            // Assert (debug red screen; Android release stripped so never exposed). _OverlapLeft
            // Let the children be laid out and drawn according to their natural width. This box only occupies child.width - shift, followed by Row.
            // The brothers move to the left as a whole to achieve visual overlap and hit areas that are exactly the same as negative margin.
            return _OverlapLeft(
              shift: isFirst ? 0 : overlap,
              child: GestureDetector(
                onTap: () {
                  if (targetPath != currentPath) provider.loadDirectory(targetPath);
                },
                child: _buildBreadcrumbItem(
                  context, theme,
                  label: labels[index],
                  isFirst: isFirst,
                  isActive: isLast,
                ),
              ),
            );
          }),
        ),
      ),
    ),
    );
  }

  /// Construct a tapered arrow breadcrumb item (cascading, all non-first items are concave on the
  /// left and convex on the right) Use CustomPaint's foregroundPainter to stroke along the V-shaped
  /// path, making sure that the bevel edge (the arrow concave/convex) also has a complete border
  /// and is not clipped by ClipPath.
  Widget _buildBreadcrumbItem(
    BuildContext context,
    ThemeData theme, {
    required String label,
    required bool isFirst,
    required bool isActive,
  }) {
    final bgColor = isActive
        ? theme.colorScheme.primary.withValues(alpha: 0.15)
        : theme.colorScheme.surfaceVariant.withValues(alpha: 0.5);
    final textColor = isActive
        ? theme.colorScheme.primary
        : theme.colorScheme.onSurface.withValues(alpha: 0.75);
    final fontWeight = isActive ? FontWeight.bold : FontWeight.w500;
    const arrowWidth = 8.0;
    final borderColor = isActive
        ? theme.colorScheme.primary.withValues(alpha: 0.4)
        : theme.colorScheme.onSurface.withValues(alpha: 0.12);
    final clipper = _BreadcrumbClipper(
      hasLeftIndent: !isFirst,
      hasRightArrow: true,
      arrowWidth: arrowWidth,
    );
    return CustomPaint(
      foregroundPainter: _BreadcrumbBorderPainter(
        clipper: clipper,
        color: borderColor,
        width: 1.0,
      ),
      child: ClipPath(
        clipper: clipper,
        child: Container(
          height: 22,
          padding: EdgeInsets.only(
            left: isFirst ? 6 : arrowWidth + 3,
            right: arrowWidth + 3,
          ),
          decoration: BoxDecoration(color: bgColor),
          alignment: Alignment.center,
          child: Text(
            label,
            style: TextStyle(fontSize: 11, fontWeight: fontWeight, color: textColor),
            overflow: TextOverflow.ellipsis,
            maxLines: 1,
          ),
        ),
      ),
    );
  }

/// Build top fixed area (tab + path breadcrumbs)
  Widget _buildFixedTopArea(BuildContext context, FileManagerProvider provider) {
    final theme = Theme.of(context);
    // Whether the tab bar is displayed is determined by the "Enable multiple tabs" switch and its scope of application:
    // Check whether single-window multiple tabs are allowed under single window, and check whether dual-window multiple tabs are allowed under dual window.
    // When dual windows are hidden and are not within the applicable range, the breadcrumb bar and file list below will naturally move up to make full use of screen space.
    // The browse action bar has been moved above the bottom 4-tab (see _buildCollapsibleBrowseActionBar) and the top is no longer shown.
    final hasTabs = provider.showTabBar;
    final hasAddressBar = provider.showAddressBar;
    if (!hasTabs && !hasAddressBar) {
      return const SizedBox.shrink();
    }
    // Note (do not delete): You can only use hasTabs to judge here. Do not add conditions such as "hide the tab bar when there is a single tab".
    // Reason: The extra layer of background at the top has nothing to do with the tab bar (the real root cause is the AppBar primary of the inner Scaffold
    // The status bar occupies space, see the note in Scaffold below); hiding the tab bar will only hide the +/×/long press menu and other entrances.
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hasTabs)
          DirectoryTabBar(provider: provider, scrollController: _tabScrollController),
        if (hasAddressBar)
          Padding(
            padding: const EdgeInsets.only(left: 4, right: 4),
            child: SizedBox(
              height: 22,
              child: Row(
                children: [
                  // Storage volume/network connection navigation buttons (aligned to the left, consistent in all modes)
                  GestureDetector(
                    onTap: () => _showStorageVolumeModal(context, provider),
                    child: Container(
                      height: 22,
                      width: 22,
                      decoration: BoxDecoration(
                        color: theme.colorScheme.primary.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(
                          color: theme.colorScheme.primary.withValues(alpha: 0.25),
                          width: 1,
                        ),
                      ),
                      child: Icon(Broken.arrow_down_2, size: 14, color: theme.colorScheme.primary),
                    ),
                  ),
                  const SizedBox(width: 8),
                  // Path bar: Breadcrumbs are displayed in browsing mode, and input boxes are displayed in editing mode.
                  // Press and hold the path bar in browsing mode → enter the editing mode; press and hold the path bar in editing mode → select all paths and pop up the system-level menu (copy/cut/delete/paste).
                  // Click in editing mode → Deselect all (handled natively by TextField).
                  Expanded(
                    child: GestureDetector(
                      onLongPress: () {
                        if (_isEditingPath) {
                          _selectAllPath();
                        } else {
                          _startPathEditing(provider);
                        }
                      },
                      child: _isEditingPath
                          ? TextField(
                              key: _pathTextFieldKey,
                              focusNode: _pathFocusNode,
                              controller: _pathEditController,
                              enableInteractiveSelection: true,
                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
                              decoration: InputDecoration(
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(vertical: 2),
                                border: InputBorder.none,
                                hintText: L10n.of(context).go_to_path,
                              ),
                              textInputAction: TextInputAction.go,
                              autocorrect: false,
                              onSubmitted: (_) => _submitPathNavigation(provider),
                            )
                          : _buildPathBreadcrumb(context, provider),
                    ),
                  ),
                  // Editing jump button: submit path and navigate
                  if (_isEditingPath)
                    GestureDetector(
                      onTap: () => _submitPathNavigation(provider),
                      child: Container(
                        height: 22,
                        width: 22,
                        margin: const EdgeInsets.only(left: 8),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primary.withValues(alpha: 0.10),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: theme.colorScheme.primary.withValues(alpha: 0.25),
                            width: 1,
                          ),
                        ),
                        child: Icon(Broken.arrow_right_3, size: 14, color: theme.colorScheme.primary),
                      ),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  /// Collapsible browsing action bar: Displayed above the bottom 4-tab navigation, automatically
  /// collapses when the list is scrolled down; automatically expands when scrolling up, back to the
  /// top, or scrolled to the bottom of the list. Swipe up to call up favorites: The gesture is
  /// **hanged on the browsing action bar** and cannot be hung at the bottom of the screen.
  ///
  /// The bottom edge belongs to the edge recognition area of the system gesture navigation. Swiping
  /// up will be snatched away by the system (when the navigation bar is closed, use the "bottom
  /// transparent hot zone" to test: favorites cannot pop up, and system gestures are accidentally
  /// touched). Here, the gesture is placed against the 44dp operation bar, which is consistent with
  /// the MT/NP manager's method of sliding bookmarks on the operation bar at the bottom of the file
  /// browsing page.
  ///
  /// There is no hotspot in the collapsed state (height 0): the action bar will automatically
  /// expand when you drag it back in the list, which is expected.
  Widget _buildCollapsibleBrowseActionBar(BuildContext context, FileManagerProvider provider) {
    return GestureDetector(
      // translucent: Does not intercept child hit testing, and the 5 buttons in the column can still be clicked normally.
      behavior: HitTestBehavior.translucent,
      onVerticalDragEnd: _handleSwipeUpForFavorites,
      // issue #83: Collapse/expand only rebuilds this small piece (ValueNotifier driver),
      // No longer go through full page setState to rebuild all visible list items.
      child: ValueListenableBuilder<bool>(
        valueListenable: DirectoryScreen.browseBarExpanded,
        builder: (context, expanded, child) {
          return AnimatedContainer(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeInOut,
            height: expanded ? 44 : 0,
            child: child,
          );
        },
        child: ClipRect(child: _buildBrowseActionBar(context, provider)),
      ),
    );
  }

  /// Swiping up on the action bar evokes favorites: only the "up" fast swipe is recognized;
  /// downward swiping and slow dragging are not triggered, avoiding gestures that compete with
  /// button clicks and list scrolling. Issue #85: Users can turn off this gesture in the favorites
  /// description bar to avoid accidental touches in system gesture navigation.
  void _handleSwipeUpForFavorites(DragEndDetails details) {
    if (!PreferencesService.getSwipeUpToFavorites()) return;
    final velocity = details.primaryVelocity ?? 0;
    if (velocity < -260) _openFavoritesSheet();
  }

  /// Pop up the favorites panel (swipe up gesture on the operation bar at the bottom of the
  /// browsing page). The panel is hung on the Navigator and has nothing to do with the page where
  /// it is called; it is already on the browsing page, so onNavigateToBrowse is retained here just
  /// to follow the semantics of "click favorites to go to the browsing page in one go" (including
  /// pending navigation consumption).
  void _openFavoritesSheet() {
    FavoritesSheet.show(
      context,
      provider: context.read<FileManagerProvider>(),
      onNavigateToBrowse: () => widget.onNavigateTab?.call(1),
    );
  }

  /// Unified collapse/expand entry: only update the ValueNotifier + the bottom bar shape
  /// synchronized to HomeScreen.
  ///
  /// issue #83: Folding/expanding during scrolling no longer setsState the entire page - the
  /// operation bar is partially reconstructed through the ValueListenableBuilder of
  /// [DirectoryScreen.browseBarExpanded] to avoid triggering the reconstruction of the entire list
  /// of visible items each time it is scrolled (one of the main causes of frame drops on low-end
  /// machines). Whether the top corner of the bottom bar is square or not depends on this state.
  /// Missing synchronization will cause the bottom bar and operation bar to become "misshaped" at
  /// the moment of folding.
  void _setBrowseBarVisible(bool value) {
    if (_browseBarVisible == value) return;
    _browseBarVisible = value;
    DirectoryScreen.browseBarExpanded.value = value;
  }

  /// Drive the browsing action bar to collapse/expand when the user drags the file list.
  /// [maxExtent] is the maxScrollExtent of this list (scroll notifications bubble up from each pane
  /// under dual windows).
  void _onBrowseListDrag(double delta, double offset, double maxExtent) {
    // Issue #86: When the fixed action bar is opened, the scrolling will no longer collapse; if it has been collapsed before, it will expand immediately.
    // In this way, users can see the effect immediately when they turn on the switch mid-scroll, without having to pull back.
    if (context.read<FileManagerProvider>().pinBrowseActionBar) {
      _browseBarDragAccum = 0;
      _setBrowseBarVisible(true);
      return;
    }
    // Accumulated displacement in the same direction (cleared when changing direction) to avoid finger movement/elastic rebound causing folding back and forth.
    final sameDir =
        (delta > 0 && _browseBarDragAccum > 0) || (delta < 0 && _browseBarDragAccum < 0);
    _browseBarDragAccum = sameDir ? _browseBarDragAccum + delta : delta;

    // Spread out both top and bottom ends. The reason why it expands even when it reaches the bottom: It is impossible to scroll down again after reaching the bottom.
    // If you keep it folded, people will think that the action bar has disappeared (user feedback: you have to scroll back to the last item before it appears).
    final atEdge = offset < 40 || (maxExtent > 0 && offset >= maxExtent - 40);
    if (atEdge) {
      _browseBarDragAccum = 0;
      _setBrowseBarVisible(true);
      return;
    }

    const double threshold = 10.0;
    if (_browseBarDragAccum > threshold && _browseBarVisible) {
      // Scroll down (content moves up): Collapse
      _setBrowseBarVisible(false);
      _browseBarDragAccum = 0;
    } else if (_browseBarDragAccum < -threshold && !_browseBarVisible) {
      // Scroll up (content moves down): Expand
      _setBrowseBarVisible(true);
      _browseBarDragAccum = 0;
    }
  }

  /// Browse page operation bar: Back/Forward/New/Swap left and right windows (dual windows)/Up
  ///
  /// "Copy tab" has been integrated into the dialog menu with the plus sign on the right side of
  /// the tab bar (see [DirectoryTabBar]), and the vacated slot has been given to the dual-window
  /// "Swap left and right windows".
  ///
  /// Position rules: Displayed above the bottom 4-tab navigation (bottomNavigationBar area),
  /// wrapped by [_buildCollapsibleBrowseActionBar], automatically folded/expanded as the list
  /// scrolls.
  ///
  /// Shape: Allow 16dp on each side; when assembled into a whole piece with 4-tab, only the upper
  /// corner is rounded** (the lower edge is attached to 4-tab, and the rounded corners will expose
  /// a triangular gap on both sides, making it more fragmented). When suspended alone, it is a
  /// complete capsule.
  ///
  /// The background color is [LiquidBarSurface] - sharing the same formula as 4-tab (dark pure
  /// black, light theme color mixed white), the color of the two sections at the splicing point is
  /// the same bit by bit, and there will be no "gray glass on top" in dark mode.
  Widget _buildBrowseActionBar(BuildContext context, FileManagerProvider provider) {
    final theme = Theme.of(context);
    final attached = widget.navBarAttached;
    return Padding(
      // It must be consistent with the horizontal 16 of the 4-tab in HomeScreen, otherwise the two columns will be staggered.
      padding: const EdgeInsets.symmetric(horizontal: 16),
      // issue #42 Performance optimization: Freeze the background blur of this column during file list scrolling - BackdropFilter
      // Pressing on a scrolling list saves and recalculates the background frame by frame for its area, large directories/low-end machines with lists
      // Raster overlay will drop frames. Restore after stopping; only the glass layer is rebuilt here, and the setState of the entire column is not used.
      child: ValueListenableBuilder<bool>(
        valueListenable: DirectoryScreen.browseListScrolling,
        builder: (context, scrolling, _) => LiquidBarSurface(
          borderRadius: attached
              ? const BorderRadius.vertical(top: Radius.circular(22))
              : BorderRadius.circular(22),
          // There is no bottom stroke when the piece is put together: there is no top stroke on the 4-tab below the seam, and neither side.
          // It will not synthesize a 1.2px bright line.
          bottomBorderOpacity: attached ? 0 : 1,
          // This column is pressed on the file list (outer extendBody), and the background color is only 42% black:
          // If it is not blurred, the white text in the list will show through as a gray shadow in dark mode.
          blurSigma: kLiquidGlassBlurSigma,
          // Turn off blur during scrolling (issue #42): background/stroke/highlight retention,
          // It just temporarily loses the glass feeling of "revealing the blurred background".
          blurEnabled: !scrolling,
          // issue #42: Shared opacity setting with 4-tab. **Must have the same origin** ——
          // The two columns are closely connected at the top and bottom of the browsing page and form a whole. The transparency is only one step different.
          // The seams immediately show color difference (the only reason why the glass layer was extracted in the first place).
          // When adjusted to 100%, this row will be skipped together with blurSigma (no need to blur the real background).
          opacity: context.select<FileManagerProvider, double>(
            (p) => p.navBarOpacityFor(theme.brightness),
          ),
          child: SizedBox(
            height: 44,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                // Back
                IconButton(
                  icon: Icon(
                    Broken.arrow_left_2,
                    color: provider.canGoBack ? theme.colorScheme.primary : theme.colorScheme.onSurface.withValues(alpha: 0.3),
                  ),
                  tooltip: L10n.of(context).ui_nav_back,
                  onPressed: provider.canGoBack ? () => _goBack(provider) : null,
                ),
                // go ahead
                IconButton(
                  icon: Icon(
                    Broken.arrow_right_3,
                    color: provider.canGoForward ? theme.colorScheme.primary : theme.colorScheme.onSurface.withValues(alpha: 0.3),
                  ),
                  tooltip: L10n.of(context).ui_nav_forward,
                  onPressed: provider.canGoForward ? () => _goForward(provider) : null,
                ),
                // Create a new one (copy the PopupMenuButton in the upper right corner of the AppBar)
                PopupMenuButton<String>(
                  icon: Icon(Broken.add_square, size: 26, color: theme.colorScheme.primary),
                  tooltip: L10n.of(context).ui_new,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  position: PopupMenuPosition.under,
                  elevation: 8,
                  onSelected: (val) => _handleMenuAction(context, val, provider),
                  // Remote encrypted directory: only exposes operations supported by this scenario (encrypted upload/new folder).
                  // "New File", "Compressed Package" and "New Collection" rely on local writing or local path analysis.
                  // It is not available under the cryptremote:// virtual path, so it is hidden.
                  itemBuilder: (context) => provider.activeTab.isCryptRemote
                      ? [
                          PopupMenuItem(value: 'encrypt_upload', child: Row(children: [Icon(Icons.upload_outlined, size: 20), SizedBox(width: 12), Text(L10n.of(context).crypt_remote_upload, style: TextStyle(fontWeight: FontWeight.w600))])),
                          PopupMenuItem(value: 'folder', child: Row(children: [Icon(Broken.folder, size: 20), SizedBox(width: 12), Text(L10n.of(context).msgf3a485df, style: TextStyle(fontWeight: FontWeight.w600))])),
                        ]
                      : [
                          PopupMenuItem(value: 'file', child: Row(children: [Icon(Broken.document, size: 20), SizedBox(width: 12), Text(L10n.of(context).msge48a7157, style: TextStyle(fontWeight: FontWeight.w600))])),
                          PopupMenuItem(value: 'folder', child: Row(children: [Icon(Broken.folder, size: 20), SizedBox(width: 12), Text(L10n.of(context).msgf3a485df, style: TextStyle(fontWeight: FontWeight.w600))])),
                          PopupMenuItem(value: 'archive', child: Row(children: [Icon(Broken.archive, size: 20), SizedBox(width: 12), Text(L10n.of(context).msg68ac91eb, style: TextStyle(fontWeight: FontWeight.w600))])),
                          PopupMenuItem(value: 'favorite', child: Row(children: [Icon(Broken.folder_favorite, size: 20), SizedBox(width: 12), Text(L10n.of(context).ui_new_favorite, style: TextStyle(fontWeight: FontWeight.w600))])),
                        ],
                ),
                // Swap the left and right windows: the entrance is moved here from the floating button in the middle of the double window.
                //
                // The width of the center seam belongs to the "two windows close to each other" itself, and any button pressed on it will
                // Cover the status bar a little; this only makes sense if there are two windows and at least two tabs
                // (Same as the guard condition of provider.swapPanes), single window does not occupy space directly.
                if (provider.enableSplitScreen && provider.tabs.length >= 2)
                  IconButton(
                    icon: Icon(
                      Broken.arrow_swap_horizontal,
                      color: theme.colorScheme.primary,
                    ),
                    tooltip: L10n.of(context).ui_swap_panes,
                    onPressed: provider.swapPanes,
                  ),
                // Up (enter the parent directory and record to the history stack)
                IconButton(
                  icon: Icon(
                    Broken.arrow_up_1,
                    color: provider.canGoUp ? theme.colorScheme.primary : theme.colorScheme.onSurface.withValues(alpha: 0.3),
                  ),
                  tooltip: L10n.of(context).ui_go_up,
                  onPressed: provider.canGoUp ? () => _goUp(provider) : null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _clipboardLabel(FileManagerProvider provider) {
    final prefix = provider.isCut ? L10n.of(context).ui_cut : L10n.of(context).ui_copy;
    if (provider.isRemoteClipboard) {
      final items = provider.remoteClipboardItems;
      if (items.isEmpty) return prefix;
      final name = p.basename(items.first.path);
      return items.length > 1 ? '$prefix: $name +${items.length - 1}' : '$prefix: $name';
    }
    final paths = provider.clipboardPaths;
    if (paths.isEmpty) return prefix;
    final name = p.basename(paths.first);
    return paths.length > 1 ? '$prefix: $name +${paths.length - 1}' : '$prefix: $name';
  }

  /// Open the Clipboard panel (single window).
  ///
  /// The UI, button semantics (clear/paste/paste and clear) and item icons are all unified in
  /// [showClipboardMenuSheet], which is only responsible for handing over the "paste to the current
  /// page" task to prevent single-window and dual-window implementations from drifting again.
  void _showClipboardMenuSheet(BuildContext context, FileManagerProvider provider) {
    showClipboardMenuSheet(
      context,
      provider: provider,
      onPaste: (taskIndex, {required bool clearAfterPaste}) =>
          provider.pasteClipboardTask(
            context,
            taskIndex: taskIndex,
            clearAfterPaste: clearAfterPaste,
          ),
    );
  }

  void _goBack(FileManagerProvider provider) async {
    if (_scrollController.hasClients) {
      provider.saveScrollOffset(provider.currentPath, _scrollController.offset);
    }
    // History stack backward: the target path is the previous position in the history stack, not the parent directory
    final tab = provider.activeTab;
    final prevPath = tab.historyIndex > 0
        ? tab.pathHistory[tab.historyIndex - 1]
        : p.posix.dirname(provider.currentPath);
    final handled = await provider.goBack();
    if (!handled) {
      // There is no back position (the local root directory and the history stack is empty): switch to the category page.
      widget.onNavigateTab?.call(0);
    } else if (_scrollController.hasClients) {
      final savedOffset = provider.getSavedScrollOffset(prevPath);
      _scrollController.jumpTo(savedOffset);
    }
  }

  void _goForward(FileManagerProvider provider) async {
    if (_scrollController.hasClients) {
      provider.saveScrollOffset(provider.currentPath, _scrollController.offset);
    }
    final tab = provider.activeTab;
    final nextPath = (tab.historyIndex + 1 < tab.pathHistory.length)
        ? tab.pathHistory[tab.historyIndex + 1]
        : '';
    final ok = await provider.goForward();
    if (ok && nextPath.isNotEmpty && _scrollController.hasClients) {
      _scrollController.jumpTo(provider.getSavedScrollOffset(nextPath));
    }
  }

  void _goUp(FileManagerProvider provider) async {
    if (_scrollController.hasClients) {
      provider.saveScrollOffset(provider.currentPath, _scrollController.offset);
    }
    final parentPath = p.posix.dirname(provider.currentPath);
    final handled = await provider.goUp();
    if (handled && _scrollController.hasClients) {
      final savedOffset = provider.getSavedScrollOffset(parentPath);
      _scrollController.jumpTo(savedOffset);
    }
  }

  /// Constructs a virtual folder entry that represents "return to parent directory" (MT Manager
  /// style `...`).
  FileItemModel _parentDirectoryItem(FileManagerProvider provider) {
    // The zip:// (browsing within the compressed package) path cannot be directly p.dirname - the virtual path will be cut off.
    // (Lost the internal directory after `|` / destroys the trailing slash), you must follow the provider's zip-aware parent path.
    final parentPath = provider.navigationParentPath(provider.currentPath);
    return FileItemModel(
      entity: Directory(parentPath),
      name: '...',
      path: parentPath,
      isDirectory: true,
      size: 0,
      modified: DateTime.now(),
    );
  }

  /// Render the top "Return to parent directory" item. When in non-selection mode and there is a
  /// parent directory, it is used as the 0th item in the list.
  Widget _buildParentDirectoryItem(
    BuildContext context,
    FileManagerProvider provider, {
    required bool isGrid,
  }) {
    final folder = _parentDirectoryItem(provider);
    // Click the parent directory item in the multi-select mode = exit the multi-select first, and then return to the previous level.
    void onTap() {
      if (provider.isSelectionMode) provider.clearSelection();
      _goUp(provider);
    }
    if (isGrid) {
      return FolderGridItem(
        folder: folder,
        isSelected: false,
        iconScale: provider.iconScale,
        itemPaddingMultiplier: provider.itemPaddingMultiplier,
        onTap: onTap,
        onLongPress: null,
        onIconTap: null,
        onAction: (_) {},
      );
    }
    return FolderItem(
      folder: folder,
      isSelected: false,
      iconScale: provider.iconScale,
      itemPaddingMultiplier: provider.itemPaddingMultiplier,
      onTap: onTap,
      onLongPress: null,
      onIconTap: null,
      onAction: (_) {},
    );
  }

  void _handleAction(BuildContext context, String action, String path) async {
    final provider = context.read<FileManagerProvider>();
    // zip:// (browse within compressed package) v2: allow write operations (copy/cut/delete/rename/extract),
    // Processed by the zip rewrite link of the provider layer; other actions (archive/encrypt/...) are still intercepted,
    // Avoid UI doing real file system/encryption operations on virtual paths.
    if (path.startsWith('zip://') &&
        !const ['extract', 'copy', 'cut', 'delete', 'rename'].contains(action)) {
      return;
    }
    switch (action) {
      case 'archive':
        final res = await CreateArchiveDialog.show(
          context,
          initialName: p.posix.basename(path),
          isMultiSelection: false,
        );
        if (res != null) {
          await provider.createArchive(
            archiveName: res.archiveName,
            format: res.format,
            compressionLevel: res.compressionLevel,
            password: res.password,
            splitSizeMB: res.splitSizeMB,
            deleteSource: res.deleteSource,
            separateArchives: res.separateArchives,
            targetPaths: [path],
            context: context,
          );
        }
        break;
      case 'extract':
        // zip:// entry (browsing within the compressed package): extract to the real parent directory where zip is located and refresh;
        // Ordinary compressed files still use the original direct decompression dialog box.
        if (path.startsWith('zip://')) {
          await provider.extractZipEntriesToParent([path]);
          break;
        }
        await provider.extractArchiveDirectly(context, path);
        break;
      case 'copy':
        provider.copyFile(path);
        // ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(L10n.of(context).msg4fb42e6e)));
        break;
      case 'cut':
        await handleCutWithDestination(
          context,
          provider,
          paths: [path],
          defaultCut: () async => provider.cutFile(path),
        );
        // ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(L10n.of(context).msge5212c58)));
        break;
      case 'rename':
        final isMulti = provider.selectedPaths.isNotEmpty && provider.selectedPaths.contains(path);
        if (isMulti && provider.selectedPaths.length > 1) {
          await BatchRenameDialog.show(context, provider);
        } else {
          // zip:// entries (directories with trailing slashes) use virtual path-aware display names, p.basename will get the empty string
          final currentName = FileUtils.zipEntryDisplayName(path) ?? p.posix.basename(path);
          final newName = await FileActionDialogs.showRenameDialog(
            context,
            currentName: currentName,
            title: L10n.of(context).msgc8ce4b36,
            hint: L10n.of(context).msgf139c5cf,
            actionText: L10n.of(context).msgc8ce4b36,
          );
          if (newName != null && newName.isNotEmpty) {
            try {
              await provider.renameFile(path, newName, context);
            } catch (e) {
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(L10n.of(context).e25(e))),
                );
              }
              return;
            }
            if (isMulti) {
              provider.clearSelection();
            }
          }
        }
        break;
      case 'delete':
        final isMulti = provider.selectedPaths.isNotEmpty && provider.selectedPaths.contains(path);
        final (confirm, toTrash) = await FileActionDialogs.showDeleteConfirmDialog(
          context,
          content: isMulti
              ? L10n.of(context).count1(provider.selectedPaths.length)
              : L10n.of(context).msgee14ee27,
          items: FileActionDialogs.itemsFromPaths(
            isMulti ? provider.selectedPaths : [path],
          ),
          // Entries in the Remote/Encrypted Remote tab are plain server paths (without the remote:// prefix,
          // The path cannot be determined automatically), and it is explicitly passed in according to the current tab status: these deletions are not passed
          // In the Recycle Bin, the "Move to Recycle Bin" checkbox in the dialog is grayed out and disabled.
          recycleBinSupported: !(provider.activeTab.isRemote ||
              provider.activeTab.isCryptRemote),
        );
        if (confirm) {
          try {
            if (isMulti) {
              await provider.deleteSelected(toTrash: toTrash);
            } else {
              await provider.deleteFile(path, toTrash: toTrash);
            }
          } catch (e) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(L10n.of(context).msg_delete_failed(e)), behavior: SnackBarBehavior.floating),
              );
            }
          }
        }
        break;
      case 'share':
        final paths = (provider.selectedPaths.isNotEmpty && provider.selectedPaths.contains(path))
            ? provider.selectedPaths.toList()
            : [path];
        await FolderShareService.sharePaths(context, paths);
        break;
      case 'favorite':
        final name = p.posix.basename(path);
        final isRemote = provider.currIsRemote;
        final connectionId = provider.activeTab.remoteConnection?.id;
        final isDir = isRemote ? true : await Directory(path).exists();
        final groupResult = await FileActionDialogs.showFavoriteGroupPicker(
          context,
          existingGroups: provider.getFavoriteGroups(),
        );
        if (!context.mounted) return;
        if (groupResult == null) break; // User cancels
        final group = groupResult.isEmpty ? null : groupResult;
        provider.addFavorite(path, name, isDir, isRemote: isRemote, connectionId: connectionId, group: group);
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).msg_favorited(name)), behavior: SnackBarBehavior.floating, duration: const Duration(seconds: 2)),
          );
        }
        break;
      case 'open_with':
        provider.showOpenWithSheet(context, path);
        break;
      case 'pin':
      case 'pin_to_top':
      case 'unpin':
        await provider.togglePinPath(path);
        break;
      case 'set_as_home':
        await provider.setAsHomeDirectory(path);
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(L10n.of(context).ui_set_as_home),
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 2),
            ),
          );
        }
        break;
      case 'clear_home':
        await provider.clearHomeDirectory();
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(L10n.of(context).ui_cancel_set_as_home),
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 2),
            ),
          );
        }
        break;
      case 'encrypt':
        // Remote entry (normal remote directory / remote encrypted directory): Encryption = **In-place** encryption
        // (Download → Encrypt file name and content → Write back to the same remote directory → Delete original plain text).
        // The old implementation always falls to the local encrypted link, and will inevitably throw away the remote path.
        // "The corresponding encrypted mount point was not found" (user feedback: an error was reported when clicking encryption).
        if (provider.activeTab.isRemote ||
            path.startsWith('remote://') ||
            path.startsWith('cryptremote://')) {
          await _encryptRemoteInPlace(context, provider, [path]);
        } else {
          await _handleEncrypt(context, provider, path);
        }
        break;
      case 'decrypt':
        // Remote encryption tab: ciphertext in the backend, decryption = decryption to local + plaintext writeback to replace the remote original ciphertext
        if (provider.activeTab.isCryptRemote ||
            provider.activeTab.isRemote ||
            path.startsWith('cryptremote://')) {
          await _decryptRemoteInPlace(context, provider, [path]);
        } else {
          await _handleDecrypt(context, provider, path);
        }
        break;
      case 'properties':
        if (context.mounted) {
          showDialog(
            context: context,
            builder: (ctx) => PropertiesModalDialog(
              selectedPaths: [path],
              provider: provider,
            ),
          );
        }
        break;
      case 'app_clone':
        // APK Long press the menu "Clone Application": change the package name and repackage to generate a clone installation package that can be coexisted and installed.
        if (context.mounted) {
          await AppCloneFlow.cloneApk(context, path);
        }
        break;
    }
  }

  /// Confirm that the master password is configured in "Encryption Settings".
  ///
  /// Encryption and decryption always use the master password of the encryption setting, which has
  /// nothing to do with the safe unlock password. Therefore, the user is no longer required to
  /// enter any password here: if it is configured, it will be released directly; if it is not
  /// configured, it will be directed to the setting. Returning false indicates that it is not
  /// configured and the user has not completed setup, and the caller should abort the operation.
  Future<bool> _ensureMasterPassword(BuildContext context) async {
    if (await VaultCryptService.instance.hasMasterPassword()) return true;
    if (!context.mounted) return false;
    final l10n = L10n.of(context);

    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.crypt_need_master_title),
        content: Text(l10n.crypt_need_master_body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.ui_cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.vault_go_set_password),
          ),
        ],
      ),
    );

    if (go != true || !context.mounted) return false;
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const CryptMountEditScreen()),
    );
    // Confirm again after returning (the user may have set it, or may return directly)
    return VaultCryptService.instance.hasMasterPassword();
  }

  /// Handle encryption operations
  Future<void> _handleEncrypt(BuildContext context, FileManagerProvider provider, String path) async {
    // Encryption is a "protection direction" operation, but the safe session gate (the gate only guards plaintext exports: decryption/preview/export).
    // The master password check must be retained - that is the key that actually performs the encryption (first use boots the setup).
    if (!await _ensureMasterPassword(context)) return;

    final mode = await BulkCryptActions.promptEncryptionMode(context);
    if (mode == null) return;

    final ctl = CryptProgressController();
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => ValueListenableBuilder<CryptProgressData?>(
        valueListenable: ctl.notifier,
        builder: (_, v, __) => CryptProgressDialog(message: L10n.of(context).vault_encrypting, progress: v),
      ),
    );

    try {
      if (mode == 'inplace') {
        await VaultCryptService.instance.encryptInPlace(
          sourcePath: path,
          onProgress: ctl.onOverall,
          onFileProgress: ctl.onFile,
        );
      } else {
        await VaultCryptService.instance.encryptToSandbox(
          sourcePath: path,
          onProgress: ctl.onOverall,
          onFileProgress: ctl.onFile,
        );
      }
      if (context.mounted) {
        Navigator.pop(context);
        // You must wait until the mount point is refreshed before reloading the directory, otherwise the browsing page will still enumerate according to the old mount point → display the ciphertext name
        await provider.refreshCryptMountPoints();
        await provider.loadDirectory(provider.activeTab.currentPath);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_encrypt_done)),
        );
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_encrypt_failed(e.toString()))),
        );
      }
    } finally {
      ctl.dispose();
    }
  }

  /// Handle decryption operations
  Future<void> _handleDecrypt(BuildContext context, FileManagerProvider provider, String path) async {
    // Requirement 5: Decryption also passes through the safe session gate first.
    if (!await requireVaultSessionUnlock(context)) return;
    if (!await _ensureMasterPassword(context)) return;

    final ctl = CryptProgressController();
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => ValueListenableBuilder<CryptProgressData?>(
        valueListenable: ctl.notifier,
        builder: (_, v, __) => CryptProgressDialog(message: L10n.of(context).vault_decrypting, progress: v),
      ),
    );

    try {
      await VaultCryptService.instance.decryptInPlace(
        encryptedPath: path,
        onProgress: ctl.onOverall,
        onFileProgress: ctl.onFile,
      );
      if (context.mounted) {
        Navigator.pop(context);
        // You must wait until the mount point is refreshed before reloading the directory, otherwise the browsing page will still enumerate according to the old mount point → display the ciphertext name
        await provider.refreshCryptMountPoints();
        await provider.loadDirectory(provider.activeTab.currentPath);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_decrypt_done)),
        );
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).vault_decrypt_failed(e.toString()))),
        );
      }
    } finally {
      ctl.dispose();
    }
  }

  /// Remote: Decrypt the selected ciphertext entry locally and write it back to replace the remote
  /// original ciphertext.
  Future<void> _decryptRemoteInPlace(
    BuildContext context,
    FileManagerProvider provider,
    List<String> virtualPaths,
  ) async {
    await BulkCryptActions.decryptRemoteInPlace(context, provider, virtualPaths);
  }

  /// Remote: Encrypt the selected plain text entry **in place** (download → encrypt → write back →
  /// delete the original plain text)
  Future<void> _encryptRemoteInPlace(
    BuildContext context,
    FileManagerProvider provider,
    List<String> paths,
  ) async {
    await BulkCryptActions.encryptRemoteInPlace(context, provider, paths);
  }

  /// Unified feedback on failure to create new files/folders.
  ///
  /// In restricted directories (other applications Android/{data,obb}), shell write permission and
  /// SAF authorization may be rejected by the system; in the past, the provider only returned null,
  /// and no prompt was displayed on the interface. The performance was "No response after clicking
  /// New". The real reason recorded by the provider is displayed here to facilitate users to
  /// determine whether authorization is lacking.
  void _showCreateFailure(BuildContext context, FileManagerProvider provider) {
    if (!context.mounted) return;
    final reason = provider.lastCreateError ?? '';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('${L10n.of(context).msg5fa802be}${reason.isNotEmpty ? ': $reason' : ''}'),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 4),
      ),
    );
  }

  /// Remote encryption directory: select a local file, encrypt it and upload it to the current
  /// remote encryption directory
  Future<void> _encryptUploadRemoteCrypt(
    BuildContext context,
    FileManagerProvider provider,
  ) async {
    await BulkCryptActions.encryptUploadRemoteCrypt(context, provider);
  }

  void _handleMenuAction(BuildContext context, String action, FileManagerProvider provider) async {
    switch (action) {
      case 'encrypt_upload':
        // Remote encryption directory: select a local file, encrypt it and upload it to the current remote encryption directory
        await _encryptUploadRemoteCrypt(context, provider);
        break;
      case 'file':
        final fileName = await FileActionDialogs.showTextInputDialog(
          context,
          title: L10n.of(context).msge48a7157,
          hint: L10n.of(context).ui_file_name,
          actionText: L10n.of(context).ui_create,
        );
        if (fileName != null && fileName.isNotEmpty) {
          // Name legality: Containing delimiters such as '/' will spell out nested paths and create intermediate directories.
          final problem = validateFileName(fileName);
          if (problem != null) {
            await FileActionDialogs.showWarningDialog(
              context,
              title: L10n.of(context).msg_name_invalid_title,
              content: fileNameProblemText(L10n.of(context), problem),
            );
            break;
          }
          final createdName = await provider.createFile(fileName);
          if (createdName == null) {
            // There must be feedback when creating a restricted directory fails - in the past, there was no prompt on the interface when null was returned.
            // The user only sees "No response when clicking New".
            _showCreateFailure(context, provider);
          } else if (createdName != fileName && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(L10n.of(context).filenamecreatedname(fileName, createdName)),
                behavior: SnackBarBehavior.floating,
              ),
            );
          }
        }
        break;
      case 'folder':
        final folderName = await FileActionDialogs.showTextInputDialog(
          context,
          title: L10n.of(context).msgf3a485df,
          hint: L10n.of(context).msga98473f2,
          actionText: L10n.of(context).ui_create,
        );
        if (folderName != null && folderName.isNotEmpty) {
          // Name legality: Containing delimiters such as '/' will spell out nested paths and create intermediate directories.
          final problem = validateFileName(folderName);
          if (problem != null) {
            await FileActionDialogs.showWarningDialog(
              context,
              title: L10n.of(context).msg_name_invalid_title,
              content: fileNameProblemText(L10n.of(context), problem),
            );
            break;
          }
          final createdName = await provider.createFolder(folderName);
          if (createdName == null) {
            _showCreateFailure(context, provider);
          } else {
            if (createdName != folderName && context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(L10n.of(context).foldernamecreatedname(folderName, createdName)),
                  behavior: SnackBarBehavior.floating,
                ),
              );
            }
            // The folder will be automatically opened after the new folder is successfully created.
            await provider.openCreatedFolder(createdName);
          }
        }
        break;
      case 'archive':
        final currentFolderName = p.posix.basename(provider.currentPath);
        final res = await CreateArchiveDialog.show(
          context,
          initialName: currentFolderName.isEmpty ? 'archive' : currentFolderName,
          isMultiSelection: false,
        );
        if (res != null) {
          await provider.createArchive(
            archiveName: res.archiveName,
            format: res.format,
            compressionLevel: res.compressionLevel,
            password: res.password,
            splitSizeMB: res.splitSizeMB,
            deleteSource: res.deleteSource,
            separateArchives: res.separateArchives,
            targetPaths: [provider.currentPath],
            context: context,
          );
        }
        break;
      case 'favorite':
        final currentPath = provider.currentPath;
        final name = p.posix.basename(currentPath);
        final isRemote = provider.currIsRemote;
        final connectionId = provider.activeTab.remoteConnection?.id;
        final groupResult = await FileActionDialogs.showFavoriteGroupPicker(
          context,
          existingGroups: provider.getFavoriteGroups(),
        );
        if (!context.mounted) return;
        if (groupResult == null) break; // User cancels
        final group = groupResult.isEmpty ? null : groupResult;
        provider.addFavorite(currentPath, name, true, isRemote: isRemote, connectionId: connectionId, group: group);
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).msg_favorited(name)), behavior: SnackBarBehavior.floating, duration: const Duration(seconds: 2)),
          );
        }
        break;
    }
  }

  void _showStorageVolumeModal(BuildContext context, FileManagerProvider provider) {
    final theme = Theme.of(context);
    showModalBottomSheet(
      context: context,
      backgroundColor: theme.scaffoldBackgroundColor,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) {
        final connections = NetworkConnectionsService.getConnections();
        return SafeArea(
          child: SingleChildScrollView(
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
                    padding: const EdgeInsets.symmetric(horizontal: 12.0),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Text(
                            L10n.of(context).ui_storage_volume,
                            style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        TextButton.icon(
                          style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4)),
                          icon: const Icon(Broken.folder_add, size: 18),
                          label: Text(L10n.of(context).msge4c84f81, style: TextStyle(fontSize: 14)),
                          onPressed: () async {
                            Navigator.pop(ctx);
                            final picked = await InternalFilePickerScreen.show(
                              context,
                              rootPath: provider.storageVolumes.isNotEmpty ? provider.storageVolumes.first.path : '/storage/emulated/0',
                              pickDirectory: true,
                            );
                            if (picked != null && picked.isNotEmpty) {
                              for (final path in picked) {
                                final label = p.posix.basename(path).isEmpty ? path : p.posix.basename(path);
                                provider.addPinnedFolderShortcut(path, label);
                              }
                            }
                          },
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  ...provider.storageVolumes.map((vol) {
                    final isSelected = provider.rootPath == vol.path;
                    return ListTile(
                      leading: Container(
                        width: 42,
                        height: 42,
                        decoration: BoxDecoration(
                          color: isSelected ? theme.colorScheme.primary.withValues(alpha: 0.2) : theme.colorScheme.surfaceVariant,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(vol.isInternal ? Broken.folder_open : Icons.sd_storage_rounded, color: isSelected ? theme.colorScheme.primary : theme.colorScheme.onSurface, size: 24),
                      ),
                      title: Text(vol.isInternal ? L10n.of(context).msg21cefa9b : vol.name, style: TextStyle(fontWeight: isSelected ? FontWeight.bold : FontWeight.w600, fontSize: 16)),
                      subtitle: Text(vol.path, style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurface.withValues(alpha: 0.6))),
                      trailing: isSelected ? Icon(Icons.check_circle, color: theme.colorScheme.primary) : null,
                      onTap: () {
                        Navigator.pop(ctx);
                        provider.setRootPath(vol.path);
                        provider.loadDirectory(vol.path);
                      },
                    );
                  }),
                  ListTile(
                    leading: Container(
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        color: provider.rootPath == '/' ? theme.colorScheme.primary.withValues(alpha: 0.2) : theme.colorScheme.surfaceVariant,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(Broken.cpu, color: provider.rootPath == '/' ? theme.colorScheme.primary : theme.colorScheme.onSurface, size: 24),
                    ),
                    title: Text(L10n.of(context).msgd730e478, style: TextStyle(fontWeight: provider.rootPath == '/' ? FontWeight.bold : FontWeight.w600, fontSize: 16)),
                    subtitle: Text('/', style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurface.withValues(alpha: 0.6))),
                    trailing: provider.rootPath == '/' ? Icon(Icons.check_circle, color: theme.colorScheme.primary) : null,
                    onTap: () {
                      Navigator.pop(ctx);
                      provider.setRootPath('/');
                      provider.loadDirectory('/');
                    },
                  ),
                  ...provider.pinnedFolderShortcuts.map((item) {
                    final isSelected = provider.rootPath == item.path || provider.currentPath == item.path;
                    return ListTile(
                      leading: Container(
                        width: 42,
                        height: 42,
                        decoration: BoxDecoration(
                          color: isSelected ? theme.colorScheme.primary.withValues(alpha: 0.2) : theme.colorScheme.surfaceVariant,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(Broken.folder_favorite, color: isSelected ? theme.colorScheme.primary : theme.colorScheme.onSurface, size: 24),
                      ),
                      title: Text(item.label, style: TextStyle(fontWeight: isSelected ? FontWeight.bold : FontWeight.w600, fontSize: 16)),
                      subtitle: Text(item.path, style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurface.withValues(alpha: 0.6))),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (isSelected) ...[
                            Icon(Icons.check_circle, color: theme.colorScheme.primary),
                            const SizedBox(width: 8),
                          ],
                          IconButton(
                            icon: const Icon(Broken.trash, size: 20, color: Colors.redAccent),
                            onPressed: () {
                              provider.removePinnedFolderShortcut(item.id);
                              Navigator.pop(ctx);
                              _showStorageVolumeModal(context, provider);
                            },
                          ),
                        ],
                      ),
                      onTap: () {
                        Navigator.pop(ctx);
                        provider.setRootPath(item.path);
                        provider.loadDirectory(item.path);
                      },
                    );
                  }),

                  // Network Connections Section
                  if (connections.isNotEmpty) ...[
                    const SizedBox(height: 24),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 4.0),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            L10n.of(context).msg35546526,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.bold,
                              color: theme.colorScheme.primary,
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.add_link_rounded, size: 20),
                            tooltip: L10n.of(context).msg67a6ea5e,
                            onPressed: () async {
                              Navigator.pop(ctx);
                              final added = await Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (_) => const NetworkConnectionWizardScreen(),
                                ),
                              );
                              if (added == true) {
                                _showStorageVolumeModal(context, provider);
                              }
                            },
                          ),
                        ],
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 12.0),
                      child: Divider(height: 8, thickness: 1),
                    ),
                    ...connections.map((conn) {
                      IconData iconData;
                      if (FileManagerProvider.isSmbType(conn.type)) {
                        iconData = Icons.dns_rounded;
                      } else if (conn.type == 'Dropbox') {
                        iconData = Icons.folder_shared_rounded;
                      } else if (conn.type == 'OneDrive') {
                        iconData = Icons.cloud_queue_rounded;
                      } else if (conn.type == 'Box') {
                        iconData = Icons.all_inbox_rounded;
                      } else if (conn.type == 'FTP') {
                        iconData = Icons.swap_horizontal_circle_rounded;
                      } else if (conn.type == 'SFTP') {
                        iconData = Icons.vpn_lock_rounded;
                      } else if (conn.type == 'WebDav') {
                        iconData = Icons.web_rounded;
                      } else {
                        iconData = Broken.wifi;
                      }
                      return ListTile(
                        leading: Container(
                          width: 42,
                          height: 42,
                          decoration: BoxDecoration(
                            color: theme.colorScheme.primary.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(iconData, color: theme.colorScheme.primary, size: 22),
                        ),
                        title: Text(conn.name, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
                        subtitle: Text('${conn.type} • ${conn.host}', style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurface.withValues(alpha: 0.6))),
                        trailing: IconButton(
                          icon: const Icon(Broken.trash, size: 20, color: Colors.redAccent),
                          tooltip: L10n.of(context).msgcc51d6c2,
                          onPressed: () async {
                            await NetworkConnectionsService.deleteConnection(conn.id);
                            Navigator.pop(ctx);
                            _showStorageVolumeModal(context, provider);
                          },
                        ),
                        onTap: () async {
                          Navigator.pop(ctx);
                          // Open remote connections using DirectoryScreen unified interface
                          final provider = context.read<FileManagerProvider>();
                          final client = FileManagerProvider.createRemoteClient(conn);
                          try {
                            await client.connect();
                            if (context.mounted) {
                              await provider.openRemoteTab(client, conn);
                            }
                          } catch (e) {
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(L10n.of(context).e13(e)), backgroundColor: Colors.redAccent),
                              );
                            }
                          }
                        },
                      );
                    }),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<FileManagerProvider>(
      builder: (context, provider, child) {
        // Diagnosis count (2026-11-27): This browsing page is wrapped in Consumer as a whole page.
        // Any provider notification will cause the entire page to be rerun.
        // The count is used to distinguish "triggered by notification" and "triggered by scrolling/animation" in the next real device log.
        BuildTriggerCounter.browsePageBuilds++;
        final theme = Theme.of(context);
        final isSelectionMode = provider.isSelectionMode;
        // In multi-select mode, the parent directory item and the top fixed area are also retained: to avoid jumping up the entire list and misaligning adjacent files.
        // The parent directory item does not participate in multi-selection (isSelected is always false, no long press), click = to exit multi-selection and return to the previous level.
        final showParentDirectory = provider.canGoUp;

        // Single window ↔ dual window switching: reset the action bar to expand (see the _lastSplitScreen field comment for the reason).
        // Here, change the field directly without adjusting setState - this frame will be rendered with the new value afterwards, without having to wait for one more frame.
        if (_lastSplitScreen != provider.enableSplitScreen) {
          _lastSplitScreen = provider.enableSplitScreen;
          _browseBarVisible = true;
          // SetState is deliberately not adjusted here (this frame will be rendered with the new value later), but it must be synchronized to the bottom bar.
          // Otherwise, after switching back to a single window, the bottom bar will still have a folded rounded top.
          DirectoryScreen.browseBarExpanded.value = true;
          _browseBarDragAccum = 0;
        }

        // issue #86: Fixed the action bar to be immediately expanded when the switch is changed from off to on (this page when setting the panel switch)
        // If dragging is not in progress, _onBrowseListDrag will not be triggered, so you need to explain it here).
        if (_lastPinBrowseActionBar != provider.pinBrowseActionBar) {
          _lastPinBrowseActionBar = provider.pinBrowseActionBar;
          if (provider.pinBrowseActionBar) {
            _browseBarVisible = true;
            DirectoryScreen.browseBarExpanded.value = true;
            _browseBarDragAccum = 0;
          }
        }

        if (provider.shouldScrollToHighlight) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (_scrollController.hasClients) {
              provider.resetScrollToHighlight();
              final firstHighlightedIndex = provider.currentFiles.indexWhere(
                (f) => provider.highlightedPaths.contains(f.path),
              );
              if (firstHighlightedIndex != -1) {
                double targetOffset = 0.0;
                if (provider.isGridView) {
                  final crossAxisCount = (MediaQuery.sizeOf(context).width / (110 * provider.iconScale)).floor().clamp(2, 10);
                  final row = firstHighlightedIndex ~/ crossAxisCount;
                  final itemHeight = (150 * provider.iconScale * provider.itemPaddingMultiplier).clamp(100.0, 300.0);
                  // Grid: locate the center of the row where the target file is located
                  targetOffset = row * itemHeight + itemHeight / 2;
                } else {
                  final itemHeight = (72 * provider.itemPaddingMultiplier).clamp(40.0, 150.0);
                  // List: Navigate to the center of the target file
                  targetOffset = firstHighlightedIndex * itemHeight + itemHeight / 2;
                }
                // True center: Center the target file vertically within the visible area
                final viewport = _scrollController.position.viewportDimension;
                final maxScroll = _scrollController.position.maxScrollExtent;
                final centerOffset = (targetOffset - viewport / 2).clamp(0.0, maxScroll);
                _scrollController.jumpTo(centerOffset);
              }
            }
          });
        }

        return PopScope(
          canPop: false,
          onPopInvoked: (didPop) {
            if (didPop) return;
            // When this page is not the currently displayed page (the user stays on the category page/settings page, etc.), the return is not processed:
            // Otherwise, the return of the page in the shell (media category page/viewer) will be regarded as "browsing page back".
            // Trigger onNavigateTab(0) → ShellNavigator.popAll() when in the local root directory,
            // Clear the shell stack at once. See the isActive field annotation for details.
            if (!widget.isActive) return;
            // In path editing mode, the return key gives priority to exiting editing rather than navigating.
            // Note: Only the local editing state is cleared here, and the shared mark provider.isPathEditing is handed over to home_screen
            // PopScope handles them uniformly to avoid nested PopScope calling sequences causing the return key to still cut to the category page.
            if (_isEditingPath) {
              setState(() {
                _isEditingPath = false;
              });
              _pathFocusNode.unfocus();
              return;
            }
            if (isSelectionMode) {
              provider.clearSelection();
            } else {
              // Always try to return: provider.goBack Internally handled "remote root → local root"
              // As well as edge cases such as "local root directory → category page", canGoBack should not be used to short-circuit here.
              _goBack(provider);
            }
          },
          child: Scaffold(
            // Must be the same color as the Scaffold of the outer HomeScreen (the same theme.scaffoldBackgroundColor):
            // The bottomNavigationBar slot of this page is the operation bar, with 16dp of white space on the left and right.
            // And the background color revealed under the glass layer is all taken here. As long as it is one step away from the 4-tab slot,
            // The bottom console (operation bar + 4-tab) will show a circle of color difference, making it look like a bottom board is attached.
            // AMOLED When the switch is turned on, the value itself is pure black, and there is no need to judge brightness separately.
            backgroundColor: AppTheme.getAmoledScaffoldBackground(theme),
            // Note (do not delete): You must turn off **Scaffold's own** primary - only set it for the following AppBar
            // primary: false is **invalid**.
            // What is read here is Scaffold.primary (default true). This page is located within HomeScreen's IndexedStack,
            // The status bar safe area has been consumed by the HomeScreen top bar; if it is added again here, the Material of AppBar will
            // The height of the status bar is paved with a surface-colored background bar - that is, "the layer where the browsing page is more than the category page."
            // It has nothing to do with the tab bar display or multi-tab switch.
            primary: false,
            // Content extends beyond the bottom action bar/outer 4-tab: the list passes under two pieces of glass,
            // There is no longer a "leave an empty strip above and below the field" floor look and feel (similar to HomeScreen's
            // extendBody package). body's padding.bottom will be raised to
            // The total height of the "outer bottom column + the operation bar of this page", just leave it blank in the list.
            extendBody: true,
            // Multi-select/normal mode appBars are all set to empty height: This prevents the appBar from occupying a high height during multi-selection, causing the entire list to move downward and become misaligned.
            // Exiting multi-selection is performed by the system return key (home_screen PopScope) and clicking on the selected file to cancel.
            appBar: AppBar(
              primary: false,
              automaticallyImplyLeading: false,
              surfaceTintColor: Colors.transparent,
              scrolledUnderElevation: 0,
              toolbarHeight: 0,
              // The top/bottom navigation bar is provided by HomeScreen, and an empty toolbar is set here.
              actions: const [SizedBox.shrink()],
            ),
            body: Column(
              children: [
                // Fixed area at the top (tab + path breadcrumbs): It is also retained during multi-selection to avoid jumping up and down the list.
                _buildFixedTopArea(context, provider),
                if (provider.filterType != FileFilterType.all)
                  _buildActiveFilterBanner(context, provider),
                if (provider.isLoading)
                  LinearProgressIndicator(
                    minHeight: 2.5,
                    backgroundColor: theme.colorScheme.primary.withValues(alpha: 0.1),
                    valueColor: AlwaysStoppedAnimation<Color>(theme.colorScheme.primary),
                  ),
                Expanded(
                  // The floating border of the single-window clipboard capsule: covers the entire list content area,
                  // When long-pressing and dragging, the clamp is here and will not float to the top fixed area/bottom operation bar.
                  key: _clipboardBoundaryKey,
                  child: DragTarget<DragPayload>(
                    onWillAccept: (data) {
                      if (data == null || data.paths.isEmpty) return false;
                      final sourceParent = p.posix.dirname(data.paths.first);
                      if (sourceParent == provider.currentPath) return false;
                      if (data.paths.any((x) => provider.currentPath == x || provider.currentPath.startsWith(x + p.posix.separator))) return false;
                      return true;
                    },
                    onAccept: (data) {
                      if (provider.showDragDropDialog) {
                        DragDropActionDialog.show(
                          context: context,
                          sourcePaths: data.paths,
                          initialTargetPath: provider.currentPath,
                        );
                      } else {
                        // Local drag and drop to local directory - get byte-level progress via clipboard+paste path
                        provider.setClipboard(data.paths, isCut: true);
                        provider.pasteFile(context, clearAfterPaste: true);
                      }
                    },
                    builder: (context, candidateData, rejectedData) {
                      return GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    child: provider.enableSplitScreen
                      // Dual window: The scrolling notifications of the two panes will bubble up here and uniformly drive the folding/expanding of the operation bar.
                      // Consistent with single window behavior. There was no monitoring at all before → double window scrolling does not change the folded state,
                      // If it is in the folded state before switching to the dual window, the operation bar will never appear (the height is pressed to 0).
                      ? NotificationListener<ScrollNotification>(
                          onNotification: (n) {
                            if (n is ScrollUpdateNotification && n.dragDetails != null) {
                              _onBrowseListDrag(n.scrollDelta ?? 0, n.metrics.pixels, n.metrics.maxScrollExtent);
                            }
                            return false; // Continue bubbling without affecting other listeners
                          },
                          // ⚠️ The two windows must be close to each other: there can only be two Expanded here, not the middle one
                          // Insert any fixed-width box (it will push the window open a crack), and you cannot stack things.
                          // Press on the status bar. The entrance to "Swap left and right windows" has been moved to the bottom operation bar.
                          child: Row(
                            children: [
                              Expanded(child: PaneBrowser(tabIndex: provider.paneTabIndex(0), paneIndex: 0)),
                              Expanded(child: PaneBrowser(tabIndex: provider.paneTabIndex(1), paneIndex: 1)),
                            ],
                          ),
                        )
                      : (provider.isLoading && provider.currentFiles.isEmpty && !provider.isPasting)
                          ? const Center(child: CircularProgressIndicator())
                          : provider.needsPermission
                              ? RestrictedFolderBanner(
                                  onEnableRoot: () => provider.enableRootMode(),
                                  onEnableShizuku: () => provider.enableShizukuMode(),
                                  onGoBack: provider.canGoBack ? () => _goBack(provider) : null,
                                  isRootAvailable: provider.isRootAvailable,
                                )
                              : Column(
                                  children: [
                                    // Top clipboard bar (collapse/expand) + copy/cut progress minimization floating window (single window also works, left)
                                    ValueListenableBuilder<bool>(
                                      valueListenable: provider.progressMinimized,
                                      builder: (ctx, progressMin, _) {
                                        return AnimatedContainer(
                                          duration: const Duration(milliseconds: 200),
                                          curve: Curves.easeInOut,
                                          height: (progressMin ||
                                                  provider.hasClipboard ||
                                                  provider.showFolderFileCount)
                                              ? 28.0
                                              : 0.0,
                                          padding: const EdgeInsets.symmetric(horizontal: 8),
                                          decoration: BoxDecoration(
                                            color: theme.colorScheme.surfaceVariant.withValues(alpha: 0.25),
                                            border: Border(
                                              bottom: BorderSide(
                                                color: theme.colorScheme.outline.withValues(alpha: 0.08),
                                              ),
                                            ),
                                          ),
                                          child: Stack(
                                            children: [
                                              // Bottom layer: progress dialog button + file/folder count (left-aligned to fill the entire row)
                                              Positioned.fill(
                                                child: Row(
                                                  children: [
                                                    // Left side: Copy/cut progress minimized floating window button (appears after clicking in the background, you can reopen the progress page)
                                                    if (progressMin)
                                                      GestureDetector(
                                                        onTap: () {
                                                          provider.progressNotifier.backgroundMode = false;
                                                          provider.progressMinimized.value = false;
                                                          FileOperationProgressDialog.show(ctx, provider);
                                                        },
                                                        child: Container(
                                                          width: 22,
                                                          height: 22,
                                                          margin: const EdgeInsets.only(right: 6),
                                                          decoration: BoxDecoration(
                                                            shape: BoxShape.circle,
                                                            color: theme.colorScheme.primary.withValues(alpha: 0.12),
                                                            border: Border.all(
                                                              color: theme.colorScheme.primary.withValues(alpha: 0.45),
                                                              width: 0.5,
                                                            ),
                                                          ),
                                                          child: Stack(
                                                            alignment: Alignment.center,
                                                            children: [
                                                              SizedBox(
                                                                width: 14,
                                                                height: 14,
                                                                child: CircularProgressIndicator(
                                                                  strokeWidth: 2,
                                                                  valueColor: AlwaysStoppedAnimation<Color>(
                                                                      theme.colorScheme.primary),
                                                                ),
                                                              ),
                                                              Icon(Icons.sync, size: 9, color: theme.colorScheme.primary),
                                                            ],
                                                          ),
                                                        ),
                                                      ),
                                                    // Middle: File/folder count (displayed when counting is turned on, and retained when multiple selections are made, to avoid list jumps caused by height changes in the top area)
                                                    if (provider.showFolderFileCount) ...[
                                                      const SizedBox(width: 10),
                                                      Icon(Broken.folder, size: 13, color: theme.colorScheme.onSurface.withValues(alpha: 0.7)),
                                                      const SizedBox(width: 4),
                                                      ConstrainedBox(
                                                        constraints: const BoxConstraints(maxWidth: 90),
                                                        child: Text(
                                                          L10n.of(context).ui_folders_count(
                                                            provider.currentFiles.where((e) => e.isDirectory).length,
                                                          ),
                                                          maxLines: 1,
                                                          overflow: TextOverflow.ellipsis,
                                                          style: TextStyle(
                                                            fontSize: 11,
                                                            fontWeight: FontWeight.w600,
                                                            color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                                                          ),
                                                        ),
                                                      ),
                                                      const SizedBox(width: 12),
                                                      Icon(Broken.document, size: 13, color: theme.colorScheme.onSurface.withValues(alpha: 0.7)),
                                                      const SizedBox(width: 4),
                                                      ConstrainedBox(
                                                        constraints: const BoxConstraints(maxWidth: 90),
                                                        child: Text(
                                                          L10n.of(context).ui_files_count(
                                                            provider.currentFiles.where((e) => !e.isDirectory).length,
                                                          ),
                                                          maxLines: 1,
                                                          overflow: TextOverflow.ellipsis,
                                                          style: TextStyle(
                                                            fontSize: 11,
                                                            fontWeight: FontWeight.w600,
                                                            color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ],
                                                ),
                                              ),
                                              // Top level: Clipboard summary (right aligned, temporary display, overlay count, does not disappear with scrolling)
                                              // Long press to drag and float to any position in the list; under dual windows, PaneBrowser
                                              // Each holds a button and clamps it within its own area.
                                              if (provider.hasClipboard)
                                                FloatingClipboardChip(
                                                  scope: 'single',
                                                  boundaryKey: _clipboardBoundaryKey,
                                                  label: _clipboardLabel(provider),
                                                  isCut: provider.isCut,
                                                  maxLabelWidth: 120,
                                                  visible: widget.isActive,
                                                  onTap: () => _showClipboardMenuSheet(context, provider),
                                                ),
                                            ],
                                          ),
                                        );
                                      },
                                    ),
                                    Expanded(
                                      child: NotificationListener<ScrollNotification>(
                                        onNotification: (n) {
                                          // Issue #42: The background blur of the bottom bar glass layer when scrolling starts/ends switching
                                          // (See [DirectoryScreen.browseListScrolling])——
                                          // Freeze blur during scrolling and recover after stopping.
                                          if (n is ScrollStartNotification) {
                                            DirectoryScreen.browseListScrolling.value = true;
                                          } else if (n is ScrollEndNotification) {
                                            DirectoryScreen.browseListScrolling.value = false;
                                          } else if (n is ScrollUpdateNotification && n.dragDetails != null) {
                                            _onBrowseListDrag(n.scrollDelta ?? 0, n.metrics.pixels, n.metrics.maxScrollExtent);
                                          }
                                          return false;
                                        },
                                        // ⚠️ RepaintBoundary (2026-11-27 performance fix):
                                        // The file list is the largest piece of content on the browsing page. This project originally **complete database
                                        // There is no RepaintBoundary** anywhere, so any repaint
                                        // (Bottom bar capsule animation, tab bar indicator, category card shadow...)
                                        // The dirty area will be uploaded all the way to the root, forcing the entire screen to be restarted.
                                        // Rasterization - actual machine log measurement:
                                        // Frame drop 402ms (build 56ms, raster 328ms)
                                        // The CPU side only takes 56ms, but rasterization takes 328ms.
                                        // After the border is applied, animations outside the list will no longer involve it.
                                        child: RepaintBoundary(
                                          child: CustomScrollView(
                                      controller: _scrollController,
                                      physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
                                      slivers: [
                      CupertinoSliverRefreshControl(
                        onRefresh: () => provider.loadDirectory(provider.currentPath, showLoading: false, clearCache: true),
                      ),
                      if (provider.currentFiles.isEmpty && !showParentDirectory)
                        SliverFillRemaining(
                          hasScrollBody: false,
                          child: Center(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.all(24),
                                    decoration: BoxDecoration(
                                      color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.08),
                                      shape: BoxShape.circle,
                                    ),
                                    child: Icon(
                                      Broken.folder_open,
                                      size: 72,
                                      color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.6),
                                    ),
                                  ),
                                  const SizedBox(height: 24),
                                  Text(
                                    L10n.of(context).msge9691076,
                                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                                          fontWeight: FontWeight.bold,
                                          color: Theme.of(context).colorScheme.onSurface,
                                        ),
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    L10n.of(context).msg551f98ba,
                                    textAlign: TextAlign.center,
                                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.55),
                                        ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        )
                      else
                        SliverPadding(
                          padding: EdgeInsets.only(
                            // After extendBody, the 4-tab/action bar is suspended on the list:
                            // The bottom blank = the total height of the bottom column (padding.bottom has been Scaffold
                            // Lift), add a little margin.
                            bottom: MediaQuery.paddingOf(context).bottom + 8,
                            left: provider.isGridView ? 16 : 0,
                            right: provider.isGridView ? 16 : 0,
                            top: 8,
                          ),
                          sliver: provider.isGridView
                              ? SliverGrid(
                                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                                    crossAxisCount: (MediaQuery.sizeOf(context).width / (110 * provider.iconScale)).floor().clamp(2, 10),
                                    mainAxisSpacing: (12 * provider.itemPaddingMultiplier).clamp(4.0, 24.0),
                                    crossAxisSpacing: (12 * provider.itemPaddingMultiplier).clamp(4.0, 24.0),
                                    childAspectRatio: 0.75,
                                  ),
                                  delegate: SliverChildBuilderDelegate(
                                    (context, index) {
                                      if (showParentDirectory && index == 0) {
                                        return _buildParentDirectoryItem(context, provider, isGrid: true);
                                      }
                                      final item = provider.currentFiles[index - (showParentDirectory ? 1 : 0)];
                                      final isSelected = provider.selectedPaths.contains(item.path);
                                      if (item.isDirectory) {
                                        final itemLongPress = () {
                                          provider.toggleSelection(item.path);
                                        };
                                        return DragDropHandler(
                                          path: item.path,
                                          isDirectory: true,
                                          onLongPress: itemLongPress,
                                          isRemote: item.isRemote,
                                          remoteItems: item.remoteSource != null ? [item.remoteSource!] : null,
                                          child: FolderGridItem(
                                            folder: item,
                                            isSelected: isSelected,
                                            iconScale: provider.iconScale,
                                            itemPaddingMultiplier: provider.itemPaddingMultiplier,
                                            onTap: () {
                                              if (isSelectionMode) {
                                                provider.toggleSelection(item.path);
                                              } else {
                                                _openFolder(provider, item.path);
                                              }
                                            },
                                            onLongPress: provider.enableDragDrop ? null : itemLongPress,
                                            onIconTap: itemLongPress,
                                            onAction: (action) => _handleAction(context, action, item.path),
                                          ),
                                        );
                                      } else {
                                        final itemLongPress = () {
                                          provider.toggleSelection(item.path);
                                        };
                                        return DragDropHandler(
                                          path: item.path,
                                          isDirectory: false,
                                          onLongPress: itemLongPress,
                                          isRemote: item.isRemote,
                                          remoteItems: item.remoteSource != null ? [item.remoteSource!] : null,
                                          child: FileGridItem(
                                            file: item,
                                            isSelected: isSelected,
                                            iconScale: provider.iconScale,
                                            itemPaddingMultiplier: provider.itemPaddingMultiplier,
                                            connection: item.isRemote ? provider.activeTab.remoteConnection : null,
                                            onTap: () {
                                              if (isSelectionMode) {
                                                provider.toggleSelection(item.path);
                                              } else {
                                                provider.openFile(context, item.path);
                                              }
                                            },
                                            onLongPress: provider.enableDragDrop ? null : itemLongPress,
                                            onIconTap: itemLongPress,
                                            onAction: (action) => _handleAction(context, action, item.path),
                                          ),
                                        );
                                      }
                                    },
                                    childCount: provider.currentFiles.length + (showParentDirectory ? 1 : 0),
                                  ),
                                )
                              : SliverList(
                                  delegate: SliverChildBuilderDelegate(
                                    (context, index) {
                                      if (showParentDirectory && index == 0) {
                                        return _buildParentDirectoryItem(context, provider, isGrid: false);
                                      }
                                      final item = provider.currentFiles[index - (showParentDirectory ? 1 : 0)];
                                      final isSelected = provider.selectedPaths.contains(item.path);
                                      if (item.isDirectory) {
                                        final itemLongPress = () {
                                          provider.toggleSelection(item.path);
                                        };
                                        return DragDropHandler(
                                          path: item.path,
                                          isDirectory: true,
                                          onLongPress: itemLongPress,
                                          isRemote: item.isRemote,
                                          remoteItems: item.remoteSource != null ? [item.remoteSource!] : null,
                                          child: FolderItem(
                                            folder: item,
                                            isSelected: isSelected,
                                            iconScale: provider.iconScale,
                                            itemPaddingMultiplier: provider.itemPaddingMultiplier,
                                            onTap: () {
                                              if (isSelectionMode) {
                                                provider.toggleSelection(item.path);
                                              } else {
                                                _openFolder(provider, item.path);
                                              }
                                            },
                                            onLongPress: provider.enableDragDrop ? null : itemLongPress,
                                            onIconTap: itemLongPress,
                                            onAction: (action) => _handleAction(context, action, item.path),
                                          ),
                                        );
                                      } else {
                                        final itemLongPress = () {
                                          provider.toggleSelection(item.path);
                                        };
                                        return DragDropHandler(
                                          path: item.path,
                                          isDirectory: false,
                                          onLongPress: itemLongPress,
                                          isRemote: item.isRemote,
                                          remoteItems: item.remoteSource != null ? [item.remoteSource!] : null,
                                          child: FileItem(
                                            file: item,
                                            isSelected: isSelected,
                                            iconScale: provider.iconScale,
                                            itemPaddingMultiplier: provider.itemPaddingMultiplier,
                                            connection: item.isRemote ? provider.activeTab.remoteConnection : null,
                                            showOpenWithOption: true,
                                            onTap: () {
                                              if (isSelectionMode) {
                                                provider.toggleSelection(item.path);
                                              } else {
                                                provider.openFile(context, item.path);
                                              }
                                            },
                                            onLongPress: provider.enableDragDrop ? null : itemLongPress,
                                            onIconTap: itemLongPress,
                                            onAction: (action) => _handleAction(context, action, item.path),
                                          ),
                                        );
                                      }
                                    },
                                    childCount: provider.currentFiles.length + (showParentDirectory ? 1 : 0),
                                  ),
                                ),
                        ),
                    ],
                  ),
                                ),
                                    ),
                                    ),
                                  ],
                                ),
              );
            },
          ),
        ),
      ],
    ),
            floatingActionButtonLocation: null,
            floatingActionButton: null,
            // The bottom 4-tab navigation is provided by HomeScreen; the selection mode uses the selection action bar.
            // In non-selection mode, the browsing operation bar is displayed above the 4-tab (showFloatingAddButton controls the display and hiding),
            // Automatically collapse/expand as list scrolls.
            //
            // ⚠️ You must use Column to pad a space of "outer bottom column height" below the operation bar:
            // HomeScreen's Scaffold has extendBody turned on, and the body extends to the back of the bottom bar.
            // And **this page's own** bottomNavigationBar is still attached to the bottom of the body——
            // Without padding this space, the operation bar will be completely covered by 4-tab (user feedback: Forward/Back/New
            // completely invisible). `paddingOf(context).bottom` here is exactly equal to the total height of the outer bottom column
            // (Automatically degrades to only the gesture bar height when selecting mode/closing the navigation bar), minus the 4-tab
            // Leave the top blank so that the two capsules can stick together with zero distance.
            bottomNavigationBar: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isSelectionMode)
                  SelectionActionBar(provider: provider)
                else if (provider.showFloatingAddButton)
                  _buildCollapsibleBrowseActionBar(context, provider),
                SizedBox(
                  // In selection mode, the entire bottom bar of the outer layer has given way (only the height of the gesture bar remains), and
                  // SelectionActionBar comes with SafeArea - it cannot be padded here, otherwise it will
                  // Being pushed up a bit.
                  height: isSelectionMode
                      ? 0.0
                      : (MediaQuery.paddingOf(context).bottom - kLiquidNavTopGap)
                          .clamp(0.0, double.infinity),
                ),
              ],
            ),
          ),
        );
      },
    );
  }


  Widget _buildActiveFilterBanner(BuildContext context, FileManagerProvider provider) {
    final theme = Theme.of(context);
    final filter = provider.filterType;
    String label = '';
    IconData icon = Broken.category;
    Color color = theme.colorScheme.primary;

    switch (filter) {
      case FileFilterType.all:
        break;
      case FileFilterType.documents:
        label = L10n.of(context).msg0c36f64f;
        icon = Broken.document;
        color = Colors.blueAccent;
        break;
      case FileFilterType.images:
        label = L10n.of(context).ui_images_only;
        icon = Broken.image;
        color = Colors.purpleAccent;
        break;
      case FileFilterType.audio:
        label = L10n.of(context).msg26b041dd;
        icon = Broken.music;
        color = Colors.greenAccent;
        break;
      case FileFilterType.videos:
        label = L10n.of(context).ui_videos_only;
        icon = Broken.video;
        color = Colors.redAccent;
        break;
      case FileFilterType.archives:
        label = L10n.of(context).msge632ba85;
        icon = Broken.archive;
        color = Colors.brown;
        break;
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: color.withValues(alpha: 0.25), width: 1.5),
        ),
        child: Row(
          children: [
            Icon(icon, color: color, size: 20),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                L10n.of(context).label(label),
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 13.5,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.9),
                ),
              ),
            ),
            TextButton.icon(
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                backgroundColor: color.withValues(alpha: 0.15),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              onPressed: () => provider.toggleHideFoldersInFilter(),
              icon: Icon(
                provider.hideFoldersInFilter ? Broken.folder : Broken.folder_connection,
                color: color,
                size: 15,
              ),
              label: Text(
                provider.hideFoldersInFilter ? L10n.of(context).ui_show_folders : L10n.of(context).msg0e77af8a,
                style: TextStyle(
                  color: color,
                  fontWeight: FontWeight.bold,
                  fontSize: 11,
                ),
              ),
            ),
            const SizedBox(width: 10),
            InkWell(
              onTap: () => provider.setFilterType(FileFilterType.all),
              borderRadius: BorderRadius.circular(12),
              child: Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.2),
                  shape: BoxShape.circle,
                ),
                child: Icon(Broken.close_square, color: color, size: 16),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Breadcrumb cutter: the left side can be recessed (where the arrow of the previous level is
/// inserted), and the right side can be convex (the arrow of the next level is inserted)
class _BreadcrumbClipper extends CustomClipper<Path> {
  final bool hasLeftIndent;
  final bool hasRightArrow;
  final double arrowWidth;

  _BreadcrumbClipper({required this.hasLeftIndent, required this.hasRightArrow, required this.arrowWidth});

  @override
  Path getClip(Size size) {
    final path = Path();
    // Left concave: tip inward (arrowWidth, mid), forming a V-shaped groove
    if (hasLeftIndent) {
      path.moveTo(0, 0);
      path.lineTo(arrowWidth, size.height / 2);
      path.lineTo(0, size.height);
    } else {
      path.moveTo(0, 0);
      path.lineTo(0, size.height);
    }
    // bottom
    if (hasRightArrow) {
      path.lineTo(size.width - arrowWidth, size.height);
    } else {
      path.lineTo(size.width, size.height);
    }
    // Protruding arrow on the right: tip outward (size.width, mid)
    if (hasRightArrow) {
      path.lineTo(size.width, size.height / 2);
      path.lineTo(size.width - arrowWidth, 0);
    } else {
      path.lineTo(size.width, 0);
    }
    // top
    if (hasLeftIndent) {
      path.lineTo(arrowWidth, 0);
    } else {
      path.lineTo(0, 0);
    }
    path.close();
    return path;
  }

  @override
  bool shouldReclip(covariant _BreadcrumbClipper oldDelegate) {
    return hasLeftIndent != oldDelegate.hasLeftIndent ||
        hasRightArrow != oldDelegate.hasRightArrow ||
        arrowWidth != oldDelegate.arrowWidth;
  }
}

/// Draw the border by tracing the V-shaped path, making sure that the beveled edges (arrow
/// indentations/bulges) also have a full border. Place it in the foregroundPainter of CustomPaint
/// and draw it above the ClipPath without being clipped.
class _BreadcrumbBorderPainter extends CustomPainter {
  final _BreadcrumbClipper clipper;
  final Color color;
  final double width;

  _BreadcrumbBorderPainter({
    required this.clipper,
    required this.color,
    required this.width,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(clipper.getClip(size), paint);
  }

  @override
  bool shouldRepaint(covariant _BreadcrumbBorderPainter oldDelegate) {
    return color != oldDelegate.color ||
        width != oldDelegate.width ||
        clipper.hasLeftIndent != oldDelegate.clipper.hasLeftIndent ||
        clipper.hasRightArrow != oldDelegate.clipper.hasRightArrow ||
        clipper.arrowWidth != oldDelegate.clipper.arrowWidth;
  }
}

class _AnimatedTitleButton extends StatefulWidget {
  final VoidCallback onTap;
  const _AnimatedTitleButton({required this.onTap});

  @override
  State<_AnimatedTitleButton> createState() => _AnimatedTitleButtonState();
}

class _AnimatedTitleButtonState extends State<_AnimatedTitleButton> with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _scaleAnimation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 100));
    _scaleAnimation = Tween<double>(begin: 1.0, end: 0.94).animate(CurvedAnimation(parent: _controller, curve: Curves.easeInOut));
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) => Transform.scale(
        scale: _scaleAnimation.value,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            splashColor: theme.colorScheme.primary.withValues(alpha: 0.3),
            highlightColor: theme.colorScheme.primary.withValues(alpha: 0.15),
            onTapDown: (_) => _controller.forward(),
            onTapCancel: () => _controller.reverse(),
            onTap: () {
              _controller.reverse();
              widget.onTap();
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10.0, vertical: 6.0),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    L10n.of(context).ui_files,
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 22, letterSpacing: -0.5),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primary.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(Broken.arrow_down_2, size: 16, color: theme.colorScheme.primary),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Legal equivalent of negative margins (exclusively for breadcrumb overlap).
///
/// The negative margin of `Container` will trigger the `margin.isNonNegative` assertion - the
/// breadcrumbs under debug will directly red screen (the Android release assertion is stripped off,
/// and the behavior is consistent with this component, so it is never exposed). This component
/// allows the child items to be laid out and drawn according to their natural width, but this box
/// only occupies the width of `child.width - shift`, so the subsequent brothers in the Row are
/// moved to the left as a whole [shift], achieving exactly the same visual overlap, total layout
/// width, and hit area as the negative margin (the child items draw overflows 8px from the right
/// side of this box, and is covered by the right neighbor drawn later).
class _OverlapLeft extends SingleChildRenderObjectWidget {
  const _OverlapLeft({required this.shift, required super.child});

  /// The horizontal amount by which this box shrinks relative to the natural width of its children.
  final double shift;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderOverlapLeft(shift);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderOverlapLeft renderObject,
  ) {
    renderObject.shift = shift;
  }
}

class _RenderOverlapLeft extends RenderProxyBox {
  _RenderOverlapLeft(this.shift);

  double shift;

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    // When horizontally unbounded (in horizontal ScrollView), the original constraint layout is used, and the child items take the natural width;
    // When bounded, the child is allowed to be wider than the box allot [shift], ensuring that the natural width is not squeezed.
    final inner = constraints.maxWidth == double.infinity
        ? constraints
        : BoxConstraints(
            minWidth: constraints.minWidth + shift,
            maxWidth: constraints.maxWidth + shift,
          );
    child.layout(inner, parentUsesSize: true);
    size = constraints.constrain(
      Size(child.size.width - shift, child.size.height),
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    // Key: Strict alignment with the drawing semantics of negative margins. Negative margin (Padding left padding is
    // -shift) will draw the child items to the left of the box origin (-shift, 0), that is, each item will bulge to the left by shift;
    // Without this step, the first and second items will only be flush (0 overlap), which will appear as an extra 8px seam in the breadcrumbs.
    if (child != null) {
      context.paintChild(child!, offset + Offset(-shift, 0));
    }
  }
}
