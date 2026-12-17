import 'package:flutter/material.dart';

import '../../services/preferences_service.dart';
import '../../services/build_trigger_counter.dart';
import '../../services/webdav_debug_log.dart';

/// In-shell page navigation (pilot: media category page/recent page).
///
/// Purpose: The content page entered from the "category page" no longer covers the bottom 4-tab -
/// the page only occupies the body area of the HomeScreen, and the `bottomNavigationBar` (4-tab /
/// tool button row) of the outer Scaffold remains visible.
///
/// Design constraints (zero impact on existing code):
/// - This Navigator is the **sibling layer** of Stack in HomeScreen body, not any tab page
/// Ancestor, so the other `Navigator.push` still falls in the root Navigator (full screen) and the behavior is unchanged.
/// - Lazy mounting: only built for the first time [push] to avoid having an extra Navigator during startup affecting the focus tree;
/// Delay unloading after the stack is cleared (wait for the exit animation to complete).
class ShellNavigator {
  ShellNavigator._();

  /// The key of the Navigator in the shell (mounted by [ShellNavigatorLayer]).
  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>();

  /// The number of pages pushed into the shell (excluding transparent base). 0 = Not used.
  static final ValueNotifier<int> depth = ValueNotifier<int>(0);

  /// The multi-selection state of the top-level page in the shell ** itself ** (for example: the
  /// partial selection set of the media category page).
  ///
  /// When true, HomeScreen will collapse the entire navigation bar (4-tab/tool button row),
  /// allowing the page's own multi-select operation bar to drop to the bottom of the screen -
  /// consistent with the existing performance of the browse page/recent pages (global
  /// `provider.isSelectionMode`), avoiding the coexistence of the "operation bar stacked above the
  /// 4-tab" two bars.
  static final ValueNotifier<bool> childSelectionMode = ValueNotifier<bool>(
    false,
  );

  /// Report/reset the multi-select state of the page in the shell (must be reset in page
  /// `dispose()`).
  static void setChildSelectionMode(bool value) {
    if (childSelectionMode.value != value) childSelectionMode.value = value;
  }

  /// Whether the top-level page in the shell is in "immersive state".
  ///
  /// For example: the video playback page control bar is automatically hidden (including locked
  /// status), and the picture viewer hides the operation buttons. When true, HomeScreen collapses
  /// the **entire navigation bar** - the page fills the entire screen (video/pictures are truly
  /// full screen); when the control bar/operation button is called out, it is set back to false,
  /// and the navigation bar is displayed.
  static final ValueNotifier<bool> childImmersive = ValueNotifier<bool>(false);

  /// Report/reset the immersive state of the page in the shell (the page `dispose()` must be
  /// reset).
  static void setChildImmersive(bool value) {
    if (childImmersive.value != value) childImmersive.value = value;
  }

  /// The merged view of "Should the navigation bar be collapsed": whether the multi-select state or
  /// the immersive state is true, it will be collapsed.
  ///
  /// Use `Listenable.merge` instead of `ValueListenableBuilder<bool>`: the latter can only
  /// subscribe to a single `ValueNotifier`, while here there are two sources to trigger the
  /// `_buildNav*` rebuild.
  ///
  /// Also merged into [depth]: The bottom column must click "Is there a page in the shell" to
  /// determine whether the top corner is spliced with the page operation bar. The shape must be
  /// recalculated when the page in the shell is pushed in/out.
  static final Listenable navBarHidden = Listenable.merge([
    childSelectionMode,
    childImmersive,
    depth,
  ]);

  /// Exit animation duration (slightly longer than the default 300ms), used to delay
  /// uninstallation.
  static const Duration _exitAnimation = Duration(milliseconds: 340);

  static _ShellNavigatorLayerState? _host;

  /// Whether there is a page in the shell (for judgment by return key/tab cutting).
  static bool get hasPages => depth.value > 0;

  /// Push the page inside the shell (preserving the bottom navigation bar).
  ///
  /// When the host is unavailable, it degrades to a normal full-screen push, ensuring that any call
  /// point will not be invalidated due to this.
  ///
  /// ## ⚠️ Why can’t the waiting logic here only be `await` once (2026-11-28 Round 11)
  ///
  /// The original implementation is:
  /// ```dart
  /// if (navigatorKey.currentState == null) {
  ///   host.activate();
  /// await WidgetsBinding.instance.endOfFrame; // Wait only for one frame
  /// }
  /// final nav = navigatorKey.currentState;
  /// if (nav == null) {
  ///   return Navigator.of(context, rootNavigator: true).push<T>(route);
  /// }
  /// return nav.push<T>(route);
  /// ```
  ///
  /// The problem has three levels:
  ///
  /// 1. **Just waiting for one frame is not enough**. `host.activate()` just marks `ShellNavigatorLayer` as dirty,
  /// It will take a while to actually build `Navigator` and hang `navigatorKey.currentState`
  /// **Next build**. And if the home page is doing other things in that frame (media scanning, category loading,
  /// One `setState` chain), this frame may only be enough to build the shell, Navigator’s state
  /// Not mounted yet ⇒ `nav` is still null.
  /// 2. **Degenerate paths are also unreliable**. `Navigator.of(context, rootNavigator: true)` in
  /// An exception will be thrown when `context` has expired (the page has just been rebuilt/replaced), and the exception will be swallowed by the gesture callback ⇒
  /// What the user sees is "no response at all after clicking".
  /// 3. **There is no log in the whole process** ⇒ Even if there is a problem, you can’t tell whether it was pushed or not.
  ///
  /// ⇒ Now it is changed to: **bounded retry** waits for the Navigator to be ready (up to 5
  /// frames), and then exits the shell when it is ready; if it is not ready yet, **forces
  /// degradation** to a full-screen push, and manages the whole process. The goal is simple: **Any
  /// push request must produce a visible navigation**.
  static Future<T?> push<T>(BuildContext context, Route<T> route) async {
    // When the "Navigation Bar Permanent" master switch is turned off, it degrades to full-screen push (returning to the old behavior).
    if (!PreferencesService.getPersistentTabBar()) {
      BuildTriggerCounter.navigationEvents++;
      WebdavDebugLog.logAlways('[nav] push in shell → full screen push (resident navigation bar is closed)');
      return Navigator.of(context, rootNavigator: true).push<T>(route);
    }
    final host = _host;
    if (host == null) {
      BuildTriggerCounter.navigationEvents++;
      WebdavDebugLog.logAlways('[nav] Push in the shell → Full screen push (the host in the shell is not mounted)');
      return Navigator.of(context, rootNavigator: true).push<T>(route);
    }
    // The Navigator in the shell has not been mounted yet: activate it first, and then wait for it to mount the state in a bounded manner.
    //
    // ⚠️⚠️ **You must not wait indefinitely `endOfFrame`** (2026-11-28 Eleventh round, **Root cause repair**):
    //
    // The Future of `SchedulerBinding.endOfFrame` is only available when the post-frame callback is executed
    // is completed**, and the post-frame callback** will only run when a frame is actually generated. Framework source code
    // The original text reads:
    //   "If the device's screen is currently turned off, this may wait a very
    //    long time, since frames are not scheduled while the device's screen
    //    is turned off."
    //
    // Once the App does not produce frames at this moment (the screen is off / the App is in the background / `framesEnabled == false`
    // / scheduler is busy), this Future will **never complete** ⇒ `await` hangs permanently ⇒
    // **`push` disappears silently ⇒ The user sees "No response at all"**.
    //
    // The decisive shape in the real machine log is exactly like this:
    // 09:23:44.783 `Category card onTap video` (callback executed)
    // 09:23:47.672 `Category Card onTap Document` (3 seconds later **still click on the category card on the homepage**!)
    // ⇒ The video page is not pushed up at all (`PageRouteBuilder` defaults to `opaque: true`,
    // If it is really pushed up, the category cards on the home page cannot be clicked).
    //
    // ⇒ Use "frame number + timeout" double insurance: put a timer in `Future.any`,
    // Regardless of whether the frame comes or not, it will continue to move down after 120ms (full-screen push at the bottom).
    for (int i = 0; i < 5 && navigatorKey.currentState == null; i++) {
      if (i == 0) host.activateLayer();
      // endOfFrame only guarantees "the next frame is finished", but does not guarantee "Navigator's state has been hung".
      // So here you have to loop + recheck every round instead of just awaiting once.
      await Future.any<void>(<Future<void>>[
        WidgetsBinding.instance.endOfFrame,
        // Timeout: **You must continue even if this frame does not come**, otherwise the entire push will disappear.
        Future<void>.delayed(const Duration(milliseconds: 120)),
      ]);
    }
    final nav = navigatorKey.currentState;
    if (nav == null) {
      // Bottom line: When the in-shell navigation is unavailable, you must still push the page up, and you must not "no response after clicking".
      //
      // ⚠️ The host page may have been destroyed while waiting (cut tab/rebuild home page) ⇒ At this time
      // `Navigator.of(context)` will throw an exception, and the exception will be silently swallowed by the gesture callback.
      // What the user sees is "no response at all after clicking". So do the mounted guard first.
      if (!context.mounted) {
        WebdavDebugLog.logAlways('[nav] Push in the shell → The host has been destroyed, give up this navigation');
        return null;
      }
      BuildTriggerCounter.navigationEvents++;
      WebdavDebugLog.logAlways('[nav] push in shell → full screen push (Navigator in shell is not ready)');
      return Navigator.of(context, rootNavigator: true).push<T>(route);
    }
    BuildTriggerCounter.navigationEvents++;
    WebdavDebugLog.logAlways('[nav] Push inside the shell is normal depth=${depth.value}');
    // ⚠️ The Future returned by `nav.push` is not completed until the page is popped out.
    // You must not await here (it will hang the caller for dozens of minutes).
    return nav.push<T>(route);
  }

  /// Collapse all pages in the shell (if expanded).
  static void popAll() {
    final nav = navigatorKey.currentState;
    if (nav == null || !hasPages) return;
    WebdavDebugLog.logAlways(
      '[nav] popAll request depth=${ShellNavigator.depth.value}\n${StackTrace.current}',
    );
    nav.popUntil((r) => r.isFirst);
  }

  /// Return key: close the page inside the shell. Returning true indicates that this return has
  /// been consumed.
  ///
  /// Use `maybePop` instead of `pop` to respect the `PopScope` of the page itself (such as the
  /// "exit multi-select first" logic in the multi-select state of the media category page).
  static Future<bool> popOne() async {
    final nav = navigatorKey.currentState;
    if (nav == null || !nav.canPop()) return false;
    WebdavDebugLog.logAlways(
      '[nav] popOne request depth=${ShellNavigator.depth.value}\n${StackTrace.current}',
    );
    return nav.maybePop();
  }

  static void _attach(_ShellNavigatorLayerState host) => _host = host;

  static void _detach(_ShellNavigatorLayerState host) {
    if (identical(_host, host)) _host = null;
  }

  /// The stack has been cleared: delay unloading to avoid truncating the exit animation.
  static void _scheduleUnmount() {
    Future.delayed(_exitAnimation, () {
      if (depth.value == 0) _host?.deactivateLayer();
    });
  }
}

/// Let the body of HomeScreen become a stacked container of "content + navigation layer in the
/// shell".
///
/// It is extracted separately to keep the changes of home_screen to a minimum (only one layer is
/// included, and the indentation is not rearranged).
class ShellBody extends StatelessWidget {
  const ShellBody({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Stack(children: [child, const ShellNavigatorLayer()]);
  }
}

/// An in-shell navigation layer stacked on top of the content; when not activated, it does not
/// occupy space and does not participate in hit testing.
class ShellNavigatorLayer extends StatefulWidget {
  const ShellNavigatorLayer({super.key});

  @override
  State<ShellNavigatorLayer> createState() => _ShellNavigatorLayerState();
}

class _ShellNavigatorLayerState extends State<ShellNavigatorLayer> {
  static final NavigatorObserver _observer = _ShellDepthObserver();

  bool _active = false;

  @override
  void initState() {
    super.initState();
    ShellNavigator._attach(this);
  }

  @override
  void dispose() {
    ShellNavigator._detach(this);
    super.dispose();
  }

  /// Mount the in-shell Navigator (idempotent).
  ///
  /// ⚠️ **The method name cannot be called `activate`** (11th round of corrections on 2026-11-28):
  /// `State.activate()` is the **framework's own life cycle callback** (called when the Element is
  /// reactivated and marked `@mustCallSuper`). Overriding with the same name without adjusting
  /// `super.activate()` will confuse the framework's `_debugLifecycleState` state machine - an
  /// assertion may be thrown when the element is reinserted into the tree, or `setState` may be
  /// called at the wrong life cycle stage. ⇒ Renamed `activateLayer` / `deactivateLayer` to
  /// completely distinguish it from the framework callback.
  void activateLayer() {
    if (!_active && mounted) setState(() => _active = true);
  }

  /// Unload the Navigator in the shell (can be called only when the stack is empty).
  ///
  /// The name was also changed due to a naming collision. For the reason, see [activateLayer].
  void deactivateLayer() {
    if (_active && mounted) setState(() => _active = false);
  }

  @override
  Widget build(BuildContext context) {
    if (!_active) return const SizedBox.shrink();
    return ValueListenableBuilder<int>(
      valueListenable: ShellNavigator.depth,
      builder: (context, depth, _) {
        return IgnorePointer(
          // Do not use gestures when only the transparent base is left, allowing the homepage content below to interact as usual
          // (ModalBarrier absorbs clicks as HitTestBehavior.opaque even if it has no color).
          ignoring: depth == 0,
          child: Navigator(
            key: ShellNavigator.navigatorKey,
            observers: [_observer],
            onGenerateInitialRoutes: (navigator, initialRoute) =>
                <Route<dynamic>>[_transparentBaseRoute()],
            onGenerateRoute: (settings) => _transparentBaseRoute(),
          ),
        );
      },
    );
  }

  /// Transparent base: No content is drawn, only the Navigator has initial routing.
  Route<void> _transparentBaseRoute() {
    return PageRouteBuilder<void>(
      opaque: false,
      barrierColor: null,
      barrierDismissible: false,
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (_, __, ___) => const SizedBox.shrink(),
    );
  }
}

/// Maintenance [ShellNavigator.depth]: Only count pages actually pushed in the shell (excluding
/// transparent bases).
class _ShellDepthObserver extends NavigatorObserver {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    WebdavDebugLog.logAlways(
      '[nav] didPush ${route.runtimeType} previous=${previousRoute?.runtimeType}',
    );
    if (previousRoute != null) {
      ShellNavigator.depth.value++;
      // Evidence collection: Make a note of the depth immediately after pushing. In the next log, if you see "The depth is again after push"
      // "Falls back to 0 immediately", it means that the page is closed by a certain `popAll()` (such as switching tabs) ⇒
      // What the user sees is “no response after clicking”. This is the most needed piece of evidence in this round of logs.
      BuildTriggerCounter.navigationEvents++;
      WebdavDebugLog.logAlways(
        '[nav] Push routing in the shell depth=${ShellNavigator.depth.value}',
      );
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    WebdavDebugLog.logAlways(
      '[nav] didPop ${route.runtimeType} previous=${previousRoute?.runtimeType} depth=${ShellNavigator.depth.value}',
    );
    if (previousRoute != null) _countDown('didPop', route);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    WebdavDebugLog.logAlways(
      '[nav] didRemove ${route.runtimeType} previous=${previousRoute?.runtimeType} depth=${ShellNavigator.depth.value}',
    );
    if (previousRoute != null) _countDown('didRemove', route);
  }

  void _countDown(String action, Route<dynamic> route) {
    if (ShellNavigator.depth.value > 0) {
      ShellNavigator.depth.value--;
      WebdavDebugLog.logAlways(
        '[nav] $action ${route.runtimeType} depth=${ShellNavigator.depth.value}',
      );
      if (ShellNavigator.depth.value == 0) ShellNavigator._scheduleUnmount();
    }
  }
}
