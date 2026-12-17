import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:path/path.dart' as p;
import '../../providers/file_manager_provider.dart';
import '../../core/icon_fonts/broken_icons.dart';
import 'liquid_bottom_bar.dart' show LiquidSpring;
import 'liquid_pressable.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

class DirectoryTabBar extends StatefulWidget implements PreferredSizeWidget {
  final FileManagerProvider provider;
  final ScrollController? scrollController;

  const DirectoryTabBar({super.key, required this.provider, this.scrollController});

  @override
  State<DirectoryTabBar> createState() => _DirectoryTabBarState();

  @override
  Size get preferredSize => const Size.fromHeight(32);
}

class _DirectoryTabBarState extends State<DirectoryTabBar>
    with SingleTickerProviderStateMixin {
  /// The number of tabs in the last build, used to detect "new tabs". When creating a new tab, the
  /// list automatically scrolls to the right: the new tab page is exposed, and the old tab page is
  /// squeezed out of the visible area to the left.
  int? _lastTabCount;

  /// Double-click the decision window (aligned with Flutter's kDoubleTapTimeout).
  static const Duration _doubleTapWindow = Duration(milliseconds: 300);

  /// The time/index of the last tab click (used for self-determination of double clicks, see
  /// [_handleTabTap]).
  DateTime? _lastTabTapAt;
  int? _lastTabTapIndex;

  /// Manual determination of label click/double click.
  ///
  /// ⚠️ InkWell's `onDoubleTap` can no longer be used (fixed on 2026-11-27): When the same widget
  /// in Flutter **has onTap and onDoubleTap** at the same time, the double-click recognizer will
  /// hold the pointer in the gesture arena until kDoubleTapTimeout (300ms) times out to let tap win
  /// ⇒ **The click callback is postponed for about 300ms**. On a laggy machine, if these 300ms are
  /// added to the dropped frames, the tab bar will behave like "no response when clicked, and you
  /// have to click twice to switch to it."
  ///
  /// Change to self-determination: click **immediately** to close the label (zero delay); the
  /// second click on the same label within 300ms is considered a double-click (close the label).
  void _handleTabTap(int index) {
    final provider = widget.provider;
    // The tag may have been closed elsewhere between the two clicks (the subscript is out of bounds) → just ignore this time.
    if (index < 0 || index >= provider.tabs.length) return;
    final now = DateTime.now();
    final lastAt = _lastTabTapAt;
    final isDouble = _lastTabTapIndex == index &&
        lastAt != null &&
        now.difference(lastAt) <= _doubleTapWindow;
    if (isDouble) {
      _lastTabTapAt = null;
      _lastTabTapIndex = null;
      if (provider.tabs.length > 1 && !provider.tabs[index].isPinned) {
        provider.closeTab(index);
      }
      return;
    }
    _lastTabTapAt = now;
    _lastTabTapIndex = index;
    provider.setActiveTab(index);
  }

  /// Horizontal spacing between labels (white space on the right side of each label). The indicator
  /// width needs to be deducted, otherwise the capsule will be 4dp wider than the label and press
  /// into the adjacent label.
  static const double _tabGap = 4;

  /// Stack in scrolling content (the common anchor point of the indicator and label row, used to
  /// obtain relative coordinates).
  final GlobalKey _stackKey = GlobalKey();

  /// The GlobalKey of each tab page can be reused by pressing `tab.id` (tags can be added or
  /// deleted, and the subscripts will change. Using subscripts as keys will misplace the
  /// measurement results to other tags).
  final Map<String, GlobalKey> _itemKeys = <String, GlobalKey>{};

  // ── Indicator animation (same set of spring parameters as 4-tab bottom bar)─────────────────────────
  // The two springs of displacement/width are independent: the label width is different (60~120dp),
  // Moving only left will cause the capsule to "stretch" between the wide and narrow labels, making it look sticky.
  late final LiquidSpring _indLeft =
      LiquidSpring(stiffness: 1000, dampingRatio: 1, initial: 0);
  late final LiquidSpring _indWidth =
      LiquidSpring(stiffness: 1000, dampingRatio: 1, initial: 0);

  /// Press Bulb (0..1): Like the bottom bar, the indicator slightly enlarges when pressed.
  late final LiquidSpring _press =
      LiquidSpring(stiffness: 1000, dampingRatio: 1, initial: 0);

  late final Ticker _ticker = createTicker(_onTick);
  Duration? _lastTick;

  /// Whether it has been measured once (do not draw a capsule before measuring to avoid flashing an
  /// empty block to the left of all labels in the first frame).
  bool _indicatorMeasured = false;

  /// Last target value: Only when the target has really changed can the spring be re-sent.
  /// Otherwise, each frame reconstruction (build → post-frame → animateTo) will clear the spring
  /// speed to zero and the animation will become exponential approximation.
  double? _targetLeft;
  double? _targetWidth;

  void _ensureTicking() {
    if (!_ticker.isActive) {
      _lastTick = null;
      _ticker.start();
    }
  }

  void _onTick(Duration elapsed) {
    final last = _lastTick;
    _lastTick = elapsed;
    final dt = last == null
        ? 1 / 60
        : ((elapsed - last).inMicroseconds / 1000000).clamp(0.0, 0.05);
    var busy = false;
    busy = _indLeft.step(dt) || busy;
    busy = _indWidth.step(dt) || busy;
    busy = _press.step(dt) || busy;
    setState(() {});
    if (!busy) {
      _ticker.stop();
      _lastTick = null;
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  /// Measure the position of the currently active label in **scrolling content coordinates** and
  /// drive the indicator to slide over.
  ///
  /// Only relative measurements are made (relative to [__stackKey]), so there is no need to worry
  /// about the horizontal scroll offset: when scrolling, the label and the indicator are in the
  /// same translated subtree, and are naturally synchronized.
  void _syncIndicator() {
    if (!mounted) return;
    final provider = widget.provider;
    final tabs = provider.tabs;
    final index = provider.activeTabIndex;
    if (index < 0 || index >= tabs.length) return;
    final itemContext = _itemKeys[tabs[index].id]?.currentContext;
    final stackBox = _stackKey.currentContext?.findRenderObject();
    if (itemContext == null || stackBox is! RenderBox) return;
    final box = itemContext.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;

    final origin = box.localToGlobal(Offset.zero, ancestor: stackBox);
    final left = origin.dx;
    final width = math.max(0.0, box.size.width - _tabGap);

    if (!_indicatorMeasured) {
      _indicatorMeasured = true;
      _indLeft.snapTo(left);
      _indWidth.snapTo(width);
      _targetLeft = left;
      _targetWidth = width;
      setState(() {});
      return;
    }
    var started = false;
    if (_targetLeft == null || (_targetLeft! - left).abs() > 0.5) {
      _targetLeft = left;
      _indLeft.animateTo(left);
      started = true;
    }
    if (_targetWidth == null || (_targetWidth! - width).abs() > 0.5) {
      _targetWidth = width;
      _indWidth.animateTo(width);
      started = true;
    }
    if (started) _ensureTicking();
  }

  void _maybeScrollToEndOnNewTab(int currentCount) {
    final controller = widget.scrollController;
    if (controller == null || !controller.hasClients) return;
    final prev = _lastTabCount;
    if (prev != null && currentCount > prev) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !controller.hasClients) return;
        controller.animateTo(
          controller.position.maxScrollExtent,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      });
    }
    _lastTabCount = currentCount;
  }

  @override
  Widget build(BuildContext context) {
    _maybeScrollToEndOnNewTab(widget.provider.tabs.length);
    final theme = Theme.of(context);
    final tabs = widget.provider.tabs;
    // Clear the remaining keys after the label is closed to prevent the Map from growing infinitely over time.
    if (_itemKeys.length > tabs.length) {
      final live = tabs.map((t) => t.id).toSet();
      _itemKeys.removeWhere((id, _) => !live.contains(id));
    }
    // After each frame, measure the position of the active label (the position only changes with the addition or deletion of labels/changes in text).
    // Scrolling does not affect the content coordinates), so that cutting tags, changing directories, and creating new tags can automatically follow.
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncIndicator());

    // No background color Container - let the tab bar float directly on the Scaffold background,
    // It is visually integrated with the AppBar above into a whole top area (consistent with the category page).
    //
    // Structural description (same animation as 4-tab bottom bar):
    // SingleChildScrollView > Stack[sliding capsule indicator, Row(label)]
    // The indicator is in the same position as the label row **scrolling content coordinates**: the capsule naturally follows the label when scrolling horizontally.
    // There is no need to use scrollOffset to back-calculate the position every frame (that will jitter when sliding quickly).
    return SizedBox(
      height: 32,
      child: Row(
        children: [
          Expanded(
            child: Listener(
              onPointerDown: (_) {
                widget.provider.setTabBarInteracting(true);
                _press.animateTo(1);
                _ensureTicking();
              },
              onPointerUp: (_) {
                widget.provider.setTabBarInteracting(false);
                _press.animateTo(0);
                _ensureTicking();
              },
              onPointerCancel: (_) {
                widget.provider.setTabBarInteracting(false);
                _press.animateTo(0);
                _ensureTicking();
              },
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                controller: widget.scrollController,
                physics: const BouncingScrollPhysics(),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                child: RepaintBoundary(
                  // ⚠️ RepaintBoundary (2026-11-27 performance fix):
                  // The sliding capsule of the tab bar moves every frame. Originally, this project had no place in the entire database.
                  // RepaintBoundary**, the dirty area is uploaded all the way to the root ⇒ Each frame must be **the entire screen**
                  // (File List + Category Grid + Bottom Bar) Re-rasterize.
                  // Real machine log actual measurement: `Frame drop 402ms (build 56ms, raster 328ms)`.
                  // After applying the border, the capsule animation only redraws the label bar.
                  child: Stack(
                    key: _stackKey,
                    clipBehavior: Clip.none,
                    children: [
                      if (_indicatorMeasured)
                        Positioned(
                          left: _indLeft.value,
                          top: 0,
                          bottom: 0,
                          width: math.max(0.0, _indWidth.value),
                          child: IgnorePointer(child: _buildIndicator(theme)),
                        ),
                      Row(
                        children: [
                          for (var i = 0; i < tabs.length; i++)
                            _buildTabItem(context, theme, i),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          // New tab/Copy tab: **Two entries merged into one plus menu**.
          //
          // "Copy Tab" was originally a separate button in the bottom action bar, but it is combined with "New Tab"
          // It's the same type of action (open another label), but it's divided into two places and you have to find it. After merging, the plus sign pops up in place
          // Two options; the vacated operation bar slot is given to the dual-window "swap left and right windows".
          PopupMenuButton<String>(
            constraints: const BoxConstraints(),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            icon: _tabActionIcon(
              context,
              Broken.add,
              theme.colorScheme.primary,
              19,
            ),
            tooltip: L10n.of(context).msgb52d4a73,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.all(Radius.circular(16)),
            ),
            // Expand in place: The menu anchor is directly below the plus sign, rather than floating to the edge of the screen.
            position: PopupMenuPosition.under,
            elevation: 8,
            onSelected: (value) {
              final provider = widget.provider;
              if (value == 'duplicate') {
                provider.duplicateActiveTab();
              } else {
                provider.addTab(provider.rootPath);
              }
            },
            itemBuilder: (context) => [
              PopupMenuItem<String>(
                value: 'new',
                child: Row(
                  children: [
                    const Icon(Broken.add, size: 20),
                    const SizedBox(width: 12),
                    Text(
                      L10n.of(context).msgb52d4a73,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'duplicate',
                child: Row(
                  children: [
                    const Icon(Broken.copy, size: 20),
                    const SizedBox(width: 12),
                    Text(
                      L10n.of(context).msg4e9c344a,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
              ),
            ],
          ),
          // Close tab menu: "Close current/Close all" merged into one button (with a plus sign next to it)
          // Create new/copy the same in-place dialog style).
          //
          // "Close current" **Always shown**:
          // - Multi-tab → Close the currently active tab (provider.closeTab);
          // - Only 1 tab left → Cannot delete empty list (activeTab / pane mapping depends on at least
          // 1), use closeAllTabs's "reset back to local root directory tags" semantics: turn off
          // For this current session, reopen this page with a clean page.
          // "Close all" only appears when using multiple tabs: when using a single tab, it is the same as "Close current".
          // Actions, given two entrances, make it easier to click incorrectly. And **no more dialogs to confirm**: closeAllTabs
          // It is "reset back to the local root directory label" (leaving 1 label in a single window and creating 2 new labels in a dual window) rather than
          // "Close all to empty", the cost of accidentally triggering is low, and it is not worth blocking another dialog box.
          PopupMenuButton<String>(
            constraints: const BoxConstraints(),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            icon: _tabActionIcon(
              context,
              Broken.close_circle,
              // The closing action is not deletion: follow the theme color (consistent with the "New Tag" button on the left),
              // No more red - red is semantically reserved for "delete/clear" in this application.
              theme.colorScheme.primary,
              17,
            ),
            tooltip: L10n.of(context).ui_close_tab,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.all(Radius.circular(16)),
            ),
            // Expand in place: The menu is anchored directly below this button, rather than floating to the edge of the screen.
            position: PopupMenuPosition.under,
            elevation: 8,
            onSelected: (value) {
              final provider = widget.provider;
              // When a single tab is used, "Close current" and "Close all" go together. closeAllTabs: reset
              // Local root directory label (close the current session and reopen a clean page).
              if (value == 'current' && provider.tabs.length > 1) {
                provider.closeTab(provider.activeTabIndex);
              } else {
                provider.closeAllTabs();
              }
            },
            itemBuilder: (context) {
              final provider = widget.provider;
              final multi = provider.tabs.length > 1;
              return [
                // "Close Current" is always at the top of the menu: it is the only entry when using a single tab.
                PopupMenuItem<String>(
                  value: 'current',
                  child: Row(
                    children: [
                      Icon(
                        Broken.close_circle,
                        size: 20,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(width: 12),
                      Text(
                        L10n.of(context).ui_close_current_tab,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                ),
                // "Close all" only appears when there are multiple tabs.
                if (multi)
                  PopupMenuItem<String>(
                    value: 'all',
                    child: Row(
                      children: [
                        const Icon(
                          Broken.trash,
                          size: 20,
                          color: Colors.redAccent,
                        ),
                        const SizedBox(width: 12),
                        Text(
                          L10n.of(context).ui_close_all_tabs,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
              ];
            },
          ),
        ],
      ),
    );
  }

  /// The highlighted icons for the action entries (plus sign to create/copy, cross sign to close)
  /// on the right side of the tab bar: round light background + colored icons, allowing users to
  /// see at a glance that these two are clickable menu entries, rather than decorations like the
  /// label text. The light base has a transparency of 12% and is not dazzling under light and dark
  /// themes.
  Widget _tabActionIcon(
    BuildContext context,
    IconData data,
    Color color,
    double size,
  ) {
    return Container(
      width: 26,
      height: 26,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        shape: BoxShape.circle,
      ),
      child: Icon(data, size: size, color: color),
    );
  }

  /// Single tab page.
  ///
  /// Key points: The outer [Container] hangs up `tab.id` and the reused [GlobalKey] - the indicator
  /// relies on it to measure the position of each label in the scrolling content. **You cannot**
  /// hang the key inside [LiquidPressable]: pressing/selecting and popping up will apply
  /// `Transform.scale`, the measured rectangle will shake with the zoom, and the indicator will
  /// shake with it.
  Widget _buildTabItem(BuildContext context, ThemeData theme, int index) {
    final provider = widget.provider;
    final tabs = provider.tabs;
    final tab = tabs[index];
    final activeIndex = provider.activeTabIndex;
    final isRoot = tab.currentPath == provider.rootPath;
    // Dual-window multi-tab: The tab bar carries the tabs of two panes at the same time, and the three layers of semantics must be separated:
    // 1. Focus pane → sliding capsule + primary text/icon + primary stroke (strongest);
    // 2. Another pane → no capsule + **grey text** + very light secondary stroke (second level,
    // It only means "this label is occupying another window" and no longer uses the primary color to grab the focus);
    // 3. The rest of the labels → gray text + neutral light background + almost senseless stroke (third level).
    // The old implementation used `theme.colorScheme.primary` text + bold and focus for the sub pane
    // The pane is exactly the same, only the border color is different (secondary@60% is even brighter and thicker) ⇒ Both
    // The visual weights are almost the same, and it is impossible to tell which window is current (user feedback said it is "easy to confuse").
    final isSplitMulti = provider.isSplitMultiTabActive;
    final pane0 = provider.paneTabIndex(0);
    final pane1 = provider.paneTabIndex(1);
    final bool inFocusPane = isSplitMulti && index == activeIndex;
    final bool inOtherPane =
        isSplitMulti && !inFocusPane && (index == pane0 || index == pane1);
    // Unified judgment of "activated state":
    // - Dual windows with multiple tabs → focus pane tab (inFocusPane);
    // - single window → index == activeIndex.
    final bool isActiveTab = isSplitMulti ? inFocusPane : index == activeIndex;
    // The remote tab page permanently displays the "saved remote client name" to facilitate identification of which remote client it is.
    final bool useRemoteName = tab.isRemote && tab.remoteConnection != null;
    final title = useRemoteName
        ? tab.remoteConnection!.name
        : (isRoot ? L10n.of(context).msgfefea1b3 : p.basename(tab.currentPath));

    return Container(
      key: _itemKeys.putIfAbsent(tab.id, () => GlobalKey()),
      margin: const EdgeInsets.only(right: _tabGap),
      // The pressing spring is the same as the 4-tab at the bottom: press and hold the micro drum, release it and rebound;
      // The selected tag plays an additional time. Styles (base color/stroke/rounded corners) remain as is.
      child: LiquidPressable(
        selected: isActiveTab,
        pressScale: 1.06,
        popScale: 1.10,
        child: Material(
          // The selected background color is provided by the outer **sliding capsule** (the same neutral glass as the 4-tab indicator),
          // This grid must be transparent: the built-in background color will cover the capsule, and the capsule will be "jumped" when switching.
          // Rather than swiping through - that's where the inconsistent look and feel with the bottom bar comes from.
          // Unselected labels retain a very light background color (18%), otherwise the entire column will be just text,
          // There is no "frame by frame" outline; this transparency will not cover the sliding capsule.
          // The background color of the secondary window label is pressed to 10%: it is lighter than the ordinary label and has a secondary hue.
          // It can be distinguished from the "not displayed in dual windows" label, and it will not compete with the focus pane.
          color: isActiveTab
              ? Colors.transparent
              : (inOtherPane
                    ? theme.colorScheme.secondaryContainer.withValues(
                        alpha: 0.10,
                      )
                    : theme.colorScheme.surfaceContainerHighest.withValues(
                        alpha: 0.18,
                      )),
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            // ⚠️ Only onTap is hung here, **onDoubleTap is no longer hung** (see [_handleTabTap] comment).
            onTap: () => _handleTabTap(index),
            // The anchor point of the long press menu is taken from [_itemKeys] (hanging on the outer Container, which is the real
            // RenderBox). ⚠️ Never use `context.findRenderObject()` again:
            // The context obtained by `itemBuilder` is sliver's own element, and its
            // renderObject is `RenderSliver`, `as RenderBox` will be thrown directly
            // `_TypeError` ⇒ There is no response when long pressing (the root cause of "long pressing does not bring up the menu").
            onLongPress: () => _showTabMenu(context, provider, index),
            borderRadius: BorderRadius.circular(10),
            child: Container(
              constraints: const BoxConstraints(minWidth: 60, maxWidth: 120),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  // Only a very light secondary stroke is left on the secondary window: enough to show that "it is surrounded by another
                  // Window occupancy", but much weaker than the focus pane's primary@40%.
                  color: isActiveTab
                      ? theme.colorScheme.primary.withValues(alpha: 0.4)
                      : (inOtherPane
                            ? theme.colorScheme.secondary.withValues(
                                alpha: 0.22,
                              )
                            : theme.dividerColor.withValues(alpha: 0.05)),
                  width: 1.2,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildTabIcon(
                    context: context,
                    isRemote: tab.isRemote,
                    isPinned: tab.isPinned,
                    isRoot: isRoot,
                    isSelected: isActiveTab,
                    // The secondary window labels are overall darkened: the icons no longer use the primary color to avoid eye-catching the focus pane.
                    dimmed: inOtherPane,
                    size: 14,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      title.isEmpty ? '/' : title,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: isActiveTab
                            ? FontWeight.bold
                            : FontWeight.w500,
                        // Only the focus pane uses the primary color; the secondary window uses translucent gray (than ordinary
                        // 0.8 is lighter for unselected tags), making it visually clear that "it is not in the current window".
                        color: isActiveTab
                            ? theme.colorScheme.primary
                            : (inOtherPane
                                  ? theme.colorScheme.onSurface.withValues(
                                      alpha: 0.55,
                                    )
                                  : theme.colorScheme.onSurface.withValues(
                                      alpha: 0.8,
                                    )),
                      ),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Sliding Capsule Indicator — The same recipe as the 4-tab bottom bar: neutral glass base
  /// (`onSurface` 10%) + 0.5px thin stroke, no primary color fill (the primary color only appears
  /// on the icon/text).
  ///
  /// It bulges slightly when pressed (+8%), aligning with the look and feel of the bottom bar
  /// `kLiquidPressScale`; the bottom bar uses 1.39 times, because its capsules are originally
  /// filled with the entire grid, and the grid here is smaller, and magnification will push
  /// adjacent labels.
  Widget _buildIndicator(ThemeData theme) {
    final scheme = theme.colorScheme;
    final scale = 1 + 0.08 * _press.value.clamp(0.0, 1.0);
    return Transform.scale(
      scale: scale,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.onSurface.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: scheme.onSurface.withValues(alpha: 0.06),
            width: 0.5,
          ),
        ),
      ),
    );
  }

  /// Icon on the left side of the label button:
  /// - Remote label → cloud icon (Broken.cloud), **directly replaces** the folder icon, making it easier to distinguish remote/local browsing pages at a glance.
  /// - Pin tag → pushpin icon; root → house icon; rest → folder icon.
  Widget _buildTabIcon({
    required BuildContext context,
    required bool isRemote,
    required bool isPinned,
    required bool isRoot,
    required bool isSelected,
    bool dimmed = false,
    double size = 14,
  }) {
    final theme = Theme.of(context);
    final Color baseColor;
    if (dimmed) {
      // Secondary window label: Press it to the intensity of "visible but not eye-catching". The thumbtack still has a bit of orange left,
      // Otherwise, it will be mistaken for an ordinary folder label (the shape can be seen, and the color is more semantically stable).
      baseColor = isPinned
          ? Colors.orange.withValues(alpha: 0.45)
          : theme.colorScheme.onSurface.withValues(alpha: 0.45);
    } else if (isPinned) {
      baseColor = Colors.orange;
    } else if (isSelected) {
      baseColor = theme.colorScheme.primary;
    } else {
      baseColor = theme.colorScheme.onSurface.withValues(alpha: 0.6);
    }
    if (isPinned) {
      return Icon(Icons.push_pin_rounded, size: size, color: baseColor);
    }
    // Remote browsing page label: directly replace the folder icon with a cloud icon
    if (isRemote) {
      return Icon(Broken.cloud, size: size, color: baseColor);
    }
    final IconData base = isRoot ? Broken.home_1 : Broken.folder;
    return Icon(base, size: size, color: baseColor);
  }

  /// Long press the tab → "Close Tab" menu.
  ///
  /// ⚠️ It must be **dialog** from the tab bar** (immediately below the long-pressed tab), not
  /// `showModalBottomSheet` at the bottom of the screen: the latter is hundreds of dp away from the
  /// finger, and the user has to lower his head to find the panel after clicking, and it is
  /// impossible to establish a sense of direction that "this menu belongs to this page".
  ///
  /// Use `showGeneralDialog` instead of naked `OverlayEntry`: it comes with a mask, clicks outside
  /// to close, returns to close, and can customize the transition direction (here, slide in from
  /// top to bottom + fade in).
  void _showTabMenu(BuildContext context, FileManagerProvider provider, int index) {
    final tab = provider.tabs[index];
    final canClose = provider.tabs.length > 1 && !tab.isPinned;
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final title = (tab.isRemote && tab.remoteConnection != null)
        ? tab.remoteConnection!.name
        : (tab.currentPath == provider.rootPath
            ? l10n.msgfefea1b3
            : p.basename(tab.currentPath));

    // Anchor point: the long-pressed label's own rectangle ([_itemKeys] is hung on the outer Container and is the real
    // RenderBox; and there is no interference from the Transform that compresses and scales). Take "label bottom + 6dp" vertically,
    // The menu expands downwards against the label bar, horizontally aligned with the center of the label, and clipped when crossing the border.
    const double menuWidth = 244;
    const double margin = 12;
    final screen = MediaQuery.sizeOf(context);
    final safeTop = MediaQuery.paddingOf(context).top;
    double left = margin;
    double top = kToolbarHeight + 40;
    final itemBox = _itemKeys[tab.id]?.currentContext?.findRenderObject();
    if (itemBox is RenderBox && itemBox.hasSize) {
      final origin = itemBox.localToGlobal(Offset.zero);
      left = origin.dx + itemBox.size.width / 2 - menuWidth / 2;
      top = origin.dy + itemBox.size.height + 6;
    }
    if (left + menuWidth > screen.width - margin) {
      left = screen.width - menuWidth - margin;
    }
    if (left < margin) left = margin;
    // Extreme cases (horizontal screen/split screen): the menu cannot fall off the screen.
    top = top.clamp(safeTop + 8, math.max(safeTop + 8, screen.height - 200));

    showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: l10n.ui_close_tab,
      barrierColor: Colors.black.withValues(alpha: 0.16),
      transitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (dialogContext, _, _) {
        return Stack(
          children: [
            Positioned(
              left: left,
              top: top,
              width: menuWidth,
              child: Material(
                color: Colors.transparent,
                child: Container(
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: theme.dividerColor.withValues(alpha: 0.08),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(
                          alpha: theme.brightness == Brightness.dark ? 0.5 : 0.16,
                        ),
                        blurRadius: 22,
                        offset: const Offset(0, 8),
                      ),
                    ],
                  ),
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          _buildTabIcon(
                            context: dialogContext,
                            isRemote: tab.isRemote,
                            isPinned: tab.isPinned,
                            isRoot: tab.currentPath == provider.rootPath,
                            isSelected: true,
                            size: 16,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              title.isEmpty ? '/' : title,
                              style: theme.textTheme.titleSmall
                                  ?.copyWith(fontWeight: FontWeight.bold),
                              overflow: TextOverflow.ellipsis,
                              maxLines: 1,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      // Small print explanation: Clearly write out the hidden operation of "double-click to close".
                      // This prevents users from having to press and hold to navigate through the menu every time.
                      Text(
                        l10n.ui_close_tab_hint,
                        style: TextStyle(
                          fontSize: 11,
                          height: 1.3,
                          color: theme.colorScheme.onSurface
                              .withValues(alpha: 0.55),
                        ),
                      ),
                      if (canClose) ...[
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            onPressed: () {
                              Navigator.pop(dialogContext);
                              provider.closeTab(index);
                            },
                            icon: const Icon(Broken.close_circle, size: 17),
                            label: Text(
                              l10n.ui_close_tab,
                              style:
                                  const TextStyle(fontWeight: FontWeight.bold),
                            ),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.redAccent,
                              side: BorderSide(
                                color: Colors.redAccent.withValues(alpha: 0.3),
                              ),
                              padding: const EdgeInsets.symmetric(vertical: 10),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ],
        );
      },
      transitionBuilder: (dialogContext, animation, _, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        // Pop down: slide a little from above the anchor point to the final position (with the fade-in, it looks like "turning down").
        // ⚠️ The displacement of SlideTransition is **in proportion to the size of the child node**, and the child node here is full screen
        // Stack ⇒ 0.018 ≈ 14dp on the 800dp screen. Only at small distances does it look like "falling off the tab bar".
        // Writing 0.14 would slide hundreds of dp, making it look like the entire page is falling.
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, -0.018),
              end: Offset.zero,
            ).animate(curved),
            child: child,
          ),
        );
      },
    );
  }
}
