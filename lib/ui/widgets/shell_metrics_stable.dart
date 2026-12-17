import 'package:flutter/material.dart';

/// ── Window indicator frozen layer of permanent page ──────────────────────────────────────────
///
/// Fixed "Soft keyboard popup/collapse stuck frame by frame like a slideshow".
///
/// Root cause chain (can be aligned line by line in flutter/material/scaffold.dart):
///
/// 1. During the soft keyboard Insets animation, the system delivers new IME insets **frame by frame**; Flutter side
/// Appears as `MediaQueryData.viewInsets.bottom` changes every frame.
/// 2. In `ScaffoldState.build`:
///     ```dart
///     final EdgeInsets minInsets = MediaQuery.paddingOf(context).copyWith(
///       bottom: _resizeToAvoidBottomInset ? MediaQuery.viewInsetsOf(context).bottom : 0.0);
///     ```
/// And `_resizeToAvoidBottomInset => widget.resizeToAvoidBottomInset?? true`
/// —— **Default is true**.
/// 3. `_ScaffoldLayout.shouldRelayout` The first item compared is
/// `oldDelegate.minInsets!= minInsets` ⇒ true per frame ⇒ entire Scaffold
/// Together with the body subtree **fully rearranged every frame**.
///
/// The home page uses `IndexedStack` to keep 4 tabs alive at the same time, and `RenderStack` will
/// **lay out all subpages**; among them, the browsing page (large file list), settings page (75
/// cards), and category grid are all rearranged, while `RenderParagraph` will redo text layout when
/// constraints change - so every frame takes tens of milliseconds, and the keyboard animation is
/// stretched into a "slide" of about one second.
///
/// ⚠️ Just turning off `resizeToAvoidBottomInset` is not enough: `MediaQueryData.padding` itself
/// will also be absorbed by viewInsets (`padding = viewPadding - viewInsets`), `padding.bottom`
/// also changes frame by frame during keyboard animation, and `minInsets` is still unstable.
///
/// Therefore, here we directly feed a "keyboard-free" `MediaQueryData` to the resident page tree:
/// `viewInsets` is cleared, `padding` is fixed to `viewPadding` (that is, the safe area when there
/// is no keyboard). The layout of the resident tree is now **completely independent** of the
/// keyboard state, and there is no need to rearrange/rebuild a single frame during animation.
///
/// Refresh timing: The frozen value is only updated when the window geometry really changes
/// (rotation/split screen/system bar visible/hidden ⇒ `size` or `viewPadding` changes), keyboard
/// insets do not trigger refresh.
///
/// Why the dialog is not affected: `showDialog` The default is `useRootNavigator: true`, which is
/// hung on the **root** Navigator; this layer is located inside the HomeScreen (a route in the root
/// Navigator) and is the **lower layer** of the dialog. The `AnimatedPadding` that comes with the
/// dialog reads the root `MediaQuery` (the one created by `WidgetsApp`), and the viewInsets are
/// updated frame by frame as usual ⇒ The dialog still moves up smoothly, and the interaction is not
/// affected.
class ShellMetricsStable extends StatefulWidget {
  const ShellMetricsStable({super.key, required this.child});

  final Widget child;

  @override
  State<ShellMetricsStable> createState() => _ShellMetricsStableState();
}

class _ShellMetricsStableState extends State<ShellMetricsStable> {
  MediaQueryData? _frozen;

  /// The window indicator after removing the keyboard component: `viewInsets` is cleared, `padding`
  /// is taken from `viewPadding`.
  ///
  /// Both must be frozen (see section ⚠️ for the reason): If you only freeze viewInsets, the
  /// padding will still be absorbed by the keyboard and change frame by frame, and `Scaffold` and
  /// `minInsets` will still be unstable.
  static MediaQueryData _freeze(MediaQueryData d) =>
      d.copyWith(viewInsets: EdgeInsets.zero, padding: d.viewPadding);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Here we deliberately **round up** MediaQuery (subscribe to the entire data): this layer itself will be rebuilt with each frame.
    // The price is just a MediaQuery wrapper; what the subtree gets is the frozen constant and will no longer be used.
    // Keyboard insets trigger - replace an entire tree of heavy reshuffling with a cheap rebuild every frame.
    final d = MediaQuery.of(context);
    final f = _frozen;
    if (f == null) {
      // First frame: Just assign the value directly. The build has not yet entered, so there is no need to setState.
      _frozen = _freeze(d);
    } else if (f.size != d.size || f.viewPadding != d.viewPadding) {
      // Rotation/split screen/system bar visibility: refresh the frozen value according to the new window geometry.
      setState(() => _frozen = _freeze(d));
    }
  }

  @override
  Widget build(BuildContext context) {
    final f = _frozen;
    // The first frame _frozen has been assigned a value in didChangeDependencies, and this is just for clarification.
    return f == null ? widget.child : MediaQuery(data: f, child: widget.child);
  }
}
