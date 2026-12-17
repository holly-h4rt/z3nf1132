import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

/// ── Liquid Pressable ───────────────────────────────────
///
/// Physical parameters that have the same origin as `LiquidBottomBar`: use a spring to slightly
/// enlarge the content (bulge) when pressed, and rebound when released; an additional "bounce" will
/// be played when the selected state changes from false to true.
///
/// Deliberately use [Listener] instead of [GestureDetector]: Listener does not participate in the
/// gesture arena, but only listens to pointer events, so it will not compete with the existing
/// InkWell / Draggable / horizontal scrolling gestures of the child - this is the prerequisite for
/// setting it on breadcrumbs (which also supports tap, long press and drag, and horizontal
/// scrolling).
///
/// The visual style does not need to be modified in any way, only scaling is added, so it can be
/// used directly on the outer layer of the existing button.
class LiquidPressable extends StatefulWidget {
  const LiquidPressable({
    super.key,
    required this.child,
    this.pressScale = 1.06,
    this.popScale = 1.09,
    this.selected = false,
  });

  final Widget child;

  /// Magnification when pressed. For small controls (breadcrumbs/tabs), set the value from 1.05 to
  /// 1.08. If it is larger, it will be squeezed together with adjacent elements.
  final double pressScale;

  /// The "bounce" peak multiple when selected.
  final double popScale;

  /// Whether it is selected. Play a dialog animation when flipping from false to true.
  final bool selected;

  @override
  State<LiquidPressable> createState() => _LiquidPressableState();
}

class _LiquidPressableState extends State<LiquidPressable>
    with TickerProviderStateMixin {
  /// Press progress of 0..1 (spring driven, slight overshoot).
  late final AnimationController _press = AnimationController.unbounded(
    vsync: this,
    value: 0,
  );

  /// Bounce progress of 0..1 (played in one go).
  late final AnimationController _pop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 260),
  );

  /// Bounce curve: first rush to the peak quickly, and then take a longer time to fall back - the
  /// peak is sharp and ends softly, which is consistent with the feel of "press down and bounce
  /// back" on the bottom bar.
  late final Animation<double> _popValue = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween<double>(
        begin: 0,
        end: 1,
      ).chain(CurveTween(curve: Curves.easeOutCubic)),
      weight: 35,
    ),
    TweenSequenceItem(
      tween: Tween<double>(
        begin: 1,
        end: 0,
      ).chain(CurveTween(curve: Curves.easeInOutCubic)),
      weight: 65,
    ),
  ]).animate(_pop);

  /// The pointer press position and whether the press has been canceled due to "too much movement"
  /// (don't keep bulging when scrolling the list).
  Offset? _downAt;
  bool _cancelled = false;

  static SpringDescription get _pressSpring => SpringDescription(
    mass: 1,
    stiffness: 1400,
    // dampingRatio ≈ 0.78: There is a slight overshoot at the moment of pressing, and it will rebound once and then stop.
    damping: 2 * 0.78 * math.sqrt(1400),
  );

  @override
  void didUpdateWidget(covariant LiquidPressable oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.selected && widget.selected) {
      _pop.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _press.dispose();
    _pop.dispose();
    super.dispose();
  }

  void _animatePress(double target) {
    _press.animateWith(
      SpringSimulation(_pressSpring, _press.value, target, _press.velocity),
    );
  }

  void _onDown(PointerDownEvent event) {
    _downAt = event.position;
    _cancelled = false;
    _animatePress(1);
  }

  void _onMove(PointerMoveEvent event) {
    final start = _downAt;
    if (start == null || _cancelled) return;
    // Anything over 12dp is treated as sliding (scrolling/dragling), and the press is canceled to avoid the entire row being enlarged when scrolling.
    if ((event.position - start).distance > 12) {
      _cancelled = true;
      _animatePress(0);
    }
  }

  void _onUp(PointerEvent event) {
    _downAt = null;
    _animatePress(0);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: _onDown,
      onPointerMove: _onMove,
      onPointerUp: _onUp,
      onPointerCancel: _onUp,
      child: AnimatedBuilder(
        animation: Listenable.merge([_press, _popValue]),
        builder: (context, child) {
          final press = _press.value.clamp(0.0, 1.3);
          final pop = _popValue.value.clamp(0.0, 1.0);
          final scale =
              1 + (widget.pressScale - 1) * press + (widget.popScale - 1) * pop;
          return Transform.scale(scale: scale, child: child);
        },
        child: widget.child,
      ),
    );
  }
}
