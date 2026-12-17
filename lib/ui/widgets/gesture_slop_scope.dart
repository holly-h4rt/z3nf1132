import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// Global gesture slop override: Relax touch tolerance to [GestureSlopScope.minTouchSlop].
///
/// ## Why is it needed (2026-11-28 Round 11, critical fix)
///
/// `GestureDetector` / `InkWell` will pour `MediaQuery.gestureSettings` into **every** gesture
/// recognizer they create, while `LongPressGestureRecognizer`'s `preAcceptSlopTolerance` will take
/// this value by default.
///
/// **Meaning: Before the long press dead line (500ms) is reached, once the accumulated finger
/// movement exceeds slop, the recognizer will be directly rejected ⇒ The long press will never
/// trigger. **
///
/// The slop reported by the platform is usually **8 logical pixels** converted from
/// `ViewConfiguration.getScaledTouchSlop()` on Android (smaller than Flutter's `kTouchSlop`=18). On
/// low-end phones such as the Huawei Enjoy e20, it is almost impossible for users to keep their
/// fingers motionless when "pressing and holding", so **all buttons that support long presses will
/// turn off if pressed for a long time** (actual user feedback), while ordinary clicks are
/// completely normal (clicks do not rely on timers, and are triggered when lifted).
///
/// ## How much to relax
///
/// 24 logical pixels: about 6.7% on a 360dp wide screen, which is approximately equal to "the
/// natural shaking of your finger when pressing and holding".
///
/// * Long press is no longer rejected due to slight jitter;
/// * The clicked "displacement tolerance before lifting" is also widened ⇒ Incidentally, the "no response after clicking" is reduced;
/// * Cost: Increased scroll/drag activation threshold from ~8dp to 24dp. It is also easy to use on low-end machines.
/// Clicking is misjudged as scrolling, and the price is worth it.
///
/// ## ⚠️ Why it must be hung in `MaterialApp.builder`
///
/// `MediaQuery.fromView` is created at the level of `View` (**higher than the entire App tree**),
/// so it can only take effect on **the entire App** if it is hung in `MaterialApp.builder` (within
/// the App tree, outside the Navigator); placing it in any page inside the App will not cover other
/// pages.
class GestureSlopScope extends StatefulWidget {
  const GestureSlopScope({super.key, required this.child});

  final Widget child;

  /// Touch tolerance lower limit (logical pixels).
  static const double minTouchSlop = 24.0;

  @override
  State<GestureSlopScope> createState() => _GestureSlopScopeState();
}

class _GestureSlopScopeState extends State<GestureSlopScope> {
  @override
  Widget build(BuildContext context) {
    // Only subscribe to gestureSettings: keyboard Insets changes will not rebuild this component.
    final DeviceGestureSettings? gs =
        MediaQuery.maybeGestureSettingsOf(context);
    final double platformSlop = gs?.touchSlop ?? kTouchSlop;
    if (platformSlop >= GestureSlopScope.minTouchSlop) {
      // The platform value is already wide enough → Keep the original value of the platform without adding an additional layer of MediaQuery.
      return widget.child;
    }
    // ⚠️ **Must be derived from parent each time**, the entire MediaQueryData cannot be cached.
    //
    // `MediaQueryData` In addition to gestureSettings, there are also keyboard insets / screen size /
    // Text scaling, etc. Cache the entire copy ⇒ When the keyboard pops up, the descendants still get the **old padding**
    // ⇒ The input box no longer avoids the keyboard (which happens to be one of the soft keyboard problems reported by users).
    //
    // Here, a new copy is issued from the parent `copyWith` every time: the new instance identity will cause the descendants to be rebuilt.
    // But this is not the same as the parent MediaQuery notifying descendants of only one path.
    // (Parent → this component → descendant), the descendant will not be rebuilt one more time.
    final MediaQueryData data = MediaQuery.of(context).copyWith(
      gestureSettings: const DeviceGestureSettings(
        touchSlop: GestureSlopScope.minTouchSlop,
      ),
    );
    return MediaQuery(data: data, child: widget.child);
  }
}
