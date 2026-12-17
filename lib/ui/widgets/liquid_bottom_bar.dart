import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';

import '../../core/theme.dart';
import '../../services/tap_latency_probe.dart';
import '../../services/webdav_debug_log.dart';
import 'liquid_glass_panel.dart';

/// ── Liquid Glass Bottom Bar──────────────────────────────
///
/// For styles and animations, refer to `LiquidBottomTabs` of Kyant0/AndroidLiquidGlass
/// (`assets/licenses/liquid-bottom-bar.txt` of Ghost Downloader v4.4.0 clearly marks the source as
/// the 2.0.0 catalog, which has been adapted twice by BiliTools `ui/liquidtabs/`).
///
/// It is fundamentally different from the implementation of "each tab has its own background color" - there is only one capsule indicator in the whole process:
/// · It does spring displacement between tabs (stiffness 1000, critical damping ⇒ follow the hand without overshooting);
/// · When pressed, the entire block is enlarged to [kLiquidPressScale] (liquid "bulge");
/// · The displacement speed is converted into "transverse stretching + longitudinal flattening" and will automatically return to zero after stopping.
/// (This is the core of "liquid state": it can't be seen in static screenshots, it can only be seen when it moves);
/// · The entire capsule translates laterally by up to [kLiquidEdgeDrift] dp (slight parallax) when dragged.
///
/// Deliberately **not using** the upstream glass effects that rely on RuntimeShader (lens
/// refraction / chromatic aberration / highlight following pointer): there is no equivalent shader
/// on the Flutter side, and forcing it will only result in a layer of gray fog. Here, "Background
/// Blur + Translucency + Fine Stroke + Top Micro Highlight" is used to approximate the glass
/// texture to ensure a consistent look and feel without dropping the frame.

/// Total bottom bar height (64dp upstream).
const double kLiquidBarHeight = 64;

/// Leave the top of the 4-tab slot blank: there is only this gap between the capsule and the safe
/// area at the bottom of the small screen.
///
/// There is only one definition for the whole project - if the browsing page wants the operation
/// bar to be "close" (zero spacing) above the 4-tab, this blank space must be removed from the
/// bottom space of the operation bar; writing a 6 on both sides will sooner or later become
/// inconsistent.
const double kLiquidNavTopGap = 6;

/// Leave the bottom of the 4-tab slot blank (between the capsule and the system gesture bar). The
/// gap between the bottom bar capsule and the bottom edge of the screen (above the gesture bar).
/// 2026-10-30 Changed to 0 according to user requirements: The 10dp floating spacing on some models
/// makes the navigation bar too upward and blocks the content at the bottom of the category page;
/// SafeArea has eaten up the height of the gesture bar, and the capsule is directly attached to the
/// bottom edge.
const double kLiquidNavBottomGap = 0;

/// Capsule content line height: 64 − 4dp above and below.
const double kLiquidInnerHeight = 56;

/// The left and right spaces inside the container are also the initial offset of the indicator.
const double kLiquidInset = 4;

/// Magnification of the indicator when pressed (upstream 78/56).
const double kLiquidPressScale = 78 / 56;

/// The magnification factor of the icon/text when pressed (upstream lerp(1, 1.2, pressProgress)).
const double kLiquidIconPressScale = 1.2;

/// The maximum lateral offset (dp) of the entire capsule when dragging.
const double kLiquidEdgeDrift = 4;

/// Single spring channel. Compose's `spring(dampingRatio, stiffness)` and Flutter's
/// [SpringDescription] Conversion relationship (mass is always 1):
///   damping = 2 * dampingRatio * sqrt(stiffness)
///
/// Public rather than private: The sliding capsule of the tab bar (`directory_tab_bar.dart`) reuses
/// it - the two animations must be the same set of physical parameters, otherwise the feel of
/// "switching tabs" and "switching 4-tab" will not match, and users can tell at a glance that they
/// are two sets of animations.
class LiquidSpring {
  LiquidSpring({
    required this.stiffness,
    required this.dampingRatio,
    required double initial,
  }) : _value = initial;

  final double stiffness;
  final double dampingRatio;

  double _value;
  double _velocity = 0;
  Simulation? _sim;
  double _t = 0;

  double get value => _value;

  /// Current speed (units/second). It is 0 when at rest.
  double get velocity => _velocity;

  bool get isAnimating => _sim != null;

  void snapTo(double v) {
    _sim = null;
    _value = v;
    _velocity = 0;
  }

  void animateTo(double target, {double velocity = 0}) {
    if (_sim == null && (_value - target).abs() < 0.0005 && velocity == 0) {
      _value = target;
      _velocity = 0;
      return;
    }
    final description = SpringDescription(
      mass: 1,
      stiffness: stiffness,
      damping: 2 * dampingRatio * math.sqrt(stiffness),
    );
    _sim = SpringSimulation(description, _value, target, velocity)
      ..tolerance = const Tolerance(distance: 0.0004, velocity: 0.0004);
    _t = 0;
  }

  /// Advance one frame and return whether it is still moving.
  bool step(double dt) {
    final sim = _sim;
    if (sim == null) {
      _velocity = 0;
      return false;
    }
    _t += dt;
    _value = sim.x(_t);
    _velocity = sim.dx(_t);
    if (sim.isDone(_t)) {
      _value = sim.x(_t);
      _velocity = 0;
      _sim = null;
      return false;
    }
    return true;
  }
}

/// The "solid bottom" surface of the field - the 4-tab capsule and the action bar at the bottom of
/// the browsing page share the same implementation.
///
/// The two columns are close to each other at the top and bottom of the browsing page, with the
/// same width on the left and right. They form a whole: as long as the background color is one step
/// different, the seams will be exposed (especially obvious in dark mode - the glass layer has 6%
/// white haze, which is one step brighter than the solid bottom, and looks like "a black bar with a
/// piece of gray glass floating on it"). So the color scheme converges here: dark `black@42%`
/// (solid black with the same origin as the top bar), light `AppTheme.lightBarBackground@90%`
/// (theme color 12% mixed with white), **no highlights**.
///
/// When [blurSigma] > 0, additional background blur is added: the browsing operation bar is pressed
/// on the file list (extendBody). If it is not blurred, the white text will show through at 58%
/// gray in dark mode; there is no content under the 4-tab paragraph, so 0 is passed.
///
/// [topBorderOpacity] / [bottomBorderOpacity] is used in the splicing state: no stroke is drawn on
/// the side of the seam (two adjacent 0.6px lines will form a bright line of about 1.2px, like a
/// crack).
class LiquidBarSurface extends StatelessWidget {
  const LiquidBarSurface({
    super.key,
    required this.borderRadius,
    this.topBorderOpacity = 1,
    this.bottomBorderOpacity = 1,
    this.blurSigma = 0,
    this.opacity,
    this.blurEnabled = true,
    this.child,
  });

  /// Panel shape. When putting it together as a whole piece, use "round the upper corners only",
  /// and when it is independent, use a complete capsule.
  final BorderRadius borderRadius;

  final double topBorderOpacity;
  final double bottomBorderOpacity;

  /// Background blur radius (dp). 0 = no blur (4-tab goes this way).
  final double blurSigma;

  /// The **effective opacity** of the base color layer (issue #42: Allow opacity adjustment / turn
  /// it off completely).
  ///
  /// `null` = Use the original formula (dark `black@42%` / light `lightBarBackground@90%`), that
  /// is, the look and feel will remain unchanged without customization. A value of 1.0 skips
  /// background blur - blurring behind the opaque panel is both invisible and pays the
  /// frame-by-frame recalculation cost of BackdropFilter.
  final double? opacity;

  /// Whether to allow background blur (issue #42 performance degradation switch, semantics are the
  /// same as [LiquidGlassPanel.blurEnabled]).
  final bool blurEnabled;

  /// Panel content. When omitted the panel fills the parent constraint (used as a pure background
  /// layer).
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;

    final Color surfaceColor;
    if (opacity == null) {
      surfaceColor = isDark
          ? Colors.black.withValues(alpha: 0.42)
          : AppTheme.lightBarBackground(scheme).withValues(alpha: 0.9);
    } else {
      final base = isDark ? Colors.black : AppTheme.lightBarBackground(scheme);
      surfaceColor = base.withValues(alpha: opacity!.clamp(0.0, 1.0));
    }
    final effectiveBlur =
        (!blurEnabled || (opacity != null && opacity! >= 0.999)) ? 0.0 : blurSigma;

    BorderSide side(double opacity) {
      if (opacity <= 0.001) return BorderSide.none;
      return BorderSide(
        color: scheme.onSurface.withValues(alpha: 0.08 * opacity),
        width: kLiquidGlassBorderWidth,
      );
    }

    final surface = DecoratedBox(
      decoration: BoxDecoration(
        color: surfaceColor,
        borderRadius: borderRadius,
        border: Border(
          top: side(topBorderOpacity),
          bottom: side(bottomBorderOpacity),
          left: side(1),
          right: side(1),
        ),
      ),
      child: child ?? const SizedBox.expand(),
    );

    // When the background is solid, the entire BackdropFilter is skipped (the reason is the same as LiquidGlassPanel).
    if (effectiveBlur <= 0) {
      return ClipRRect(borderRadius: borderRadius, child: surface);
    }
    // Blur can only work on your own back: cut the shape first and then BackdropFilter, otherwise there will be a burr outside the rounded corners.
    return ClipRRect(
      borderRadius: borderRadius,
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(
          sigmaX: effectiveBlur,
          sigmaY: effectiveBlur,
          tileMode: TileMode.mirror,
        ),
        child: surface,
      ),
    );
  }
}

/// Liquid glass bottom rail. The content is provided by [itemBuilder]. This component is only
/// responsible for containers, indicators and animations.
class LiquidBottomBar extends StatefulWidget {
  const LiquidBottomBar({
    super.key,
    required this.itemCount,
    required this.selectedIndex,
    required this.onSelect,
    required this.itemBuilder,
    this.onLongPressItem,
    this.height = kLiquidBarHeight,
    this.attachedTop = false,
    this.showGlassPlate = true,
    this.opacity,
  }) : assert(itemCount > 0);

  final int itemCount;
  final int selectedIndex;
  final ValueChanged<int> onSelect;

  /// Item-by-item content builder. `selected` is determined uniformly by the bottom column
  /// (including -1 means no selection).
  final Widget Function(BuildContext context, int index, bool selected)
  itemBuilder;

  final ValueChanged<int>? onLongPressItem;
  final double height;

  /// Whether it is "integrated into one piece" with the element above (the action bar of the
  /// browsing page).
  ///
  /// When true, the top corners are changed to square corners: both pieces leave 16dp left and
  /// right margins and are close to each other. When put together, they become a continuous
  /// container - if the top corners are still rounded, a triangular gap will be exposed on both
  /// sides, which will make it more fragmented.
  final bool attachedTop;

  /// Whether to draw the outer glass base (translucent base + background blur + top highlight).
  ///
  /// When false, draw a "solid background capsule": theme color background + stroke, **no blur, no
  /// highlight** (the 4-tab on the homepage now takes this form - the background color follows the
  /// theme and is consistent with the top bar, but the blur layer is missing). The browsing page
  /// operation bar is still an independent glass capsule (including blur), which is formed
  /// separately from this component.
  final bool showGlassPlate;

  /// Baseplate opacity (issue #42). `null` = Keep the original glass recipe.
  ///
  /// Note that it must be passed to **Bottom** ([LiquidBarSurface]): `showGlassPlate: false`. When
  /// the user sees it is the solid bottom capsule, the transparency adjustment must fall on it to
  /// make sense.
  final double? opacity;

  @override
  State<LiquidBottomBar> createState() => _LiquidBottomBarState();
}

class _LiquidBottomBarState extends State<LiquidBottomBar>
    with SingleTickerProviderStateMixin {
  /// Position: in "tab number" as the unit, 0..itemCount-1.
  late LiquidSpring _position;
  late LiquidSpring _press;
  late LiquidSpring _drift;

  /// Toggles indicator visibility (0 = fully hidden, 1 = fully shown).
  ///
  /// [selectedIndex] is -1, which means "the current page does not belong to any tab in the bottom
  /// bar" (settings page/global search page/various shell pages). At this point, the capsule must
  /// be faded out as a whole: leaving it in place will turn it into a "ghost shadow" without text,
  /// making it look like a tab is still selected.
  late LiquidSpring _presence;

  late final Ticker _ticker = createTicker(_onTick);
  Duration? _lastTick;
  bool _pointerDown = false;
  double _dragStartValue = 0;
  double _dragDx = 0;
  double _tabWidth = 1;

  @override
  void initState() {
    super.initState();
    final maxIndex = math.max(0, widget.itemCount - 1);
    _position = LiquidSpring(
      stiffness: 1000,
      dampingRatio: 1,
      initial: widget.selectedIndex.clamp(0, maxIndex).toDouble(),
    );
    _press = LiquidSpring(stiffness: 1000, dampingRatio: 1, initial: 0);
    _drift = LiquidSpring(stiffness: 300, dampingRatio: 0.5, initial: 0);
    _presence = LiquidSpring(
      stiffness: 700,
      dampingRatio: 1,
      initial: widget.selectedIndex >= 0 ? 1 : 0,
    );
  }

  @override
  void didUpdateWidget(covariant LiquidBottomBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final hasSelection = widget.selectedIndex >= 0;
    if (widget.itemCount != oldWidget.itemCount) {
      final maxIndex = math.max(0, widget.itemCount - 1);
      _position.snapTo(widget.selectedIndex.clamp(0, maxIndex).toDouble());
      _presence.snapTo(hasSelection ? 1 : 0);
    } else if (widget.selectedIndex != oldWidget.selectedIndex) {
      if (hasSelection) {
        // Return to a certain tab from "unselected": first align the position directly with the target and then fade in.
        // Otherwise, it will slide over from the old position where you stayed on the previous page, and it will look like you went to the wrong door.
        if (_presence.value < 0.01) {
          _position.snapTo(widget.selectedIndex.toDouble());
        } else {
          _position.animateTo(widget.selectedIndex.toDouble());
        }
      }
      // Fade in place when unselected, and the position remains unchanged - you don’t have to slide again when you return to the same tab next time.
      _presence.animateTo(hasSelection ? 1 : 0);
      _ensureTicking();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  void _ensureTicking() {
    if (!_ticker.isActive) {
      _lastTick = null;
      _ticker.start();
    }
  }

  void _onTick(Duration elapsed) {
    final last = _lastTick;
    _lastTick = elapsed;
    // The first frame does not have the timestamp of the previous frame; at the same time, the dt is clamped to within 50ms to avoid the spring jumping directly to the head when the frame is dropped.
    final dt = last == null
        ? 1 / 60
        : ((elapsed - last).inMicroseconds / 1000000).clamp(0.0, 0.05);

    var busy = false;
    busy = _position.step(dt) || busy;
    busy = _press.step(dt) || busy;
    busy = _drift.step(dt) || busy;
    busy = _presence.step(dt) || busy;

    setState(() {});

    if (!busy && !_pointerDown) {
      _ticker.stop();
      _lastTick = null;
    }
  }

  void _handleTap(int index) {
    // Forensic probe: Confirm "the click callback really arrived" and how late it arrived (2026-11-27).
    TapLatencyProbe.markControlTap(index);
    _position.animateTo(index.toDouble());
    _ensureTicking();
    widget.onSelect(index);
  }

  void _handlePointerDown(PointerDownEvent event) {
    _pointerDown = true;
    _press.animateTo(1);
    _ensureTicking();
  }

  void _handlePointerUp(PointerEvent event) {
    _pointerDown = false;
    _press.animateTo(0);
    _ensureTicking();
  }

  void _handleDragStart(DragStartDetails details) {
    _dragStartValue = _position.value;
    _dragDx = 0;
  }

  void _handleDragUpdate(DragUpdateDetails details) {
    _dragDx += details.delta.dx;
    final maxIndex = (widget.itemCount - 1).toDouble();
    final target = (_dragStartValue + _dragDx / _tabWidth).clamp(0.0, maxIndex);
    // Retargeting every frame ⇒ Pointer "chases" the finger with spring damping, following the hand but not sticking to it.
    _position.animateTo(target);
    _drift.snapTo(_dragDx);
    _ensureTicking();
  }

  void _handleDragEnd(DragEndDetails details) {
    final maxIndex = widget.itemCount - 1;
    final index = _position.value.round().clamp(0, maxIndex);
    _position.animateTo(index.toDouble());
    _drift.animateTo(0);
    _ensureTicking();
    if (index != widget.selectedIndex) widget.onSelect(index);
  }

  void _handleDragCancel() {
    final maxIndex = widget.itemCount - 1;
    final index = _position.value.round().clamp(0, maxIndex);
    _position.animateTo(index.toDouble());
    _drift.animateTo(0);
    _ensureTicking();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final height = widget.height;
        final inner = height - kLiquidInset * 2;
        // Upstream: (maxWidth - 4dp left and right) / tabsCount.
        _tabWidth = math.max(
          1,
          (width - kLiquidInset * 2) / widget.itemCount,
        );

        // Parallax displacement of the entire capsule: dx is first normalized to ±1, and then mapped to ±4dp via EaseOut.
        final fraction = (_drift.value / (_tabWidth * 0.75)).clamp(-1.0, 1.0);
        final eased =
            fraction.sign * Curves.easeOutCubic.transform(fraction.abs());
        final panelOffset = kLiquidEdgeDrift * eased;
        // Top corner shape: attachedTop = integrated with the upper operation bar (top corner square), otherwise suspended independently
        // (The four corners are capsule rounded). Use TweenAnimationBuilder instead of taking boolean value directly——
        // The action bar will fold/expand as the list scrolls. If the shape is switched in one step, the top corner will "pop".
        const fade = Duration(milliseconds: 200);
        return TweenAnimationBuilder<double>(
          tween: Tween<double>(begin: 0, end: widget.attachedTop ? 1 : 0),
          duration: fade,
          curve: Curves.easeOutCubic,
          builder: (context, attached, _) {
            final radius = height / 2;
            final shape = BorderRadius.vertical(
              // Attached 0 → rounded corners; 1 → top corners at right angles, seamlessly connected with the operation bar.
              top: Radius.circular(radius * (1 - attached)),
              bottom: Radius.circular(radius),
            );

            return Listener(
              onPointerDown: _handlePointerDown,
              onPointerUp: _handlePointerUp,
              onPointerCancel: _handlePointerUp,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: _handleDragStart,
                onHorizontalDragUpdate: _handleDragUpdate,
                onHorizontalDragEnd: _handleDragEnd,
                onHorizontalDragCancel: _handleDragCancel,
                child: SizedBox(
                  height: height,
                  child: Transform.translate(
                    // When splicing with the operation bar, close the parallax (×1-attached): the two pieces are close together,
                    // If the bottom bar drifts a few dp horizontally, the edge will be offset from the action bar, leaving half of the stroke exposed.
                    offset: Offset(panelOffset * (1 - attached), 0),
                    // The whole is cut according to the shape of the capsule: when pressed, the indicator will be enlarged to 1.39 times, higher than the content line.
                    // If not cut, a light-colored "halo" will be exposed outside the capsule. After cutting it off, the appearance is "bulging to the edge".
                    child: ClipRRect(
                      borderRadius: shape,
                      // ⚠️ RepaintBoundary (2026-11-27 performance fix):
                      // The sliding capsule on the bottom bar + press drum ** moves every frame **. This project was originally
                      // **There is not a single RepaintBoundary in the whole library**, so the dirty area of each frame will
                      // Upload all the way to the root, forcing **full screen** (category grid + browse page file list + top bar)
                      // Re-rasterization - actual machine log measurement:
                      // Frame drop 402ms (build 56ms, raster 328ms)
                      // CPU side only takes up 56ms, but rasterization takes 328ms, which is exactly "redraw radius = whole screen"
                      // typical form.
                      //
                      // After applying the border, the capsule animation only redraws the bottom column and the two static contents above.
                      // Reuse rasterized layers directly.
                      //
                      // ⚠️ **Cannot be applied unconditionally**: BackdropFilter needs to get the **ancestor** composition layer
                      // In the real background, inserting an extra layer of borders may not be able to capture it and degrade to "only a translucent bottom,
                      // There is no blur”. So only in the form that does not contain blur (showGlassPlate=false,
                      // That is, go to the 4-tab bottom column (_buildCapsuleOutline) before adding a border.
                      child: widget.showGlassPlate
                          ? _buildBarStack(shape, attached, inner)
                          : RepaintBoundary(
                              child: _buildBarStack(shape, attached, inner),
                            ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// The three-layer content of the bottom column: glass bottom plate/sliding capsule/slot content.
  ///
  /// The purpose of extracting an independent method is to determine whether to apply
  /// RepaintBoundary according to "Is there a BackdropFilter" at the call site (see the comment at
  /// the call site).
  Widget _buildBarStack(BorderRadius shape, double attached, double inner) {
    return Stack(
      children: [
        Positioned.fill(
          child: _buildGlassContainer(shape, attached),
        ),
        Positioned.fill(child: _buildIndicator(inner)),
        Positioned.fill(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: kLiquidInset,
            ),
            child: _buildItems(),
          ),
        ),
      ],
    );
  }

  /// Glass bottom plate: Shared with the browser page action bar [LiquidGlassPanel].
  ///
  /// When [LiquidBottomBar.showGlassPlate] is false, switch to [_buildCapsuleOutline] (solid bottom
  /// capsule, no blur or highlight); when it is true, it is a complete glass panel.
  ///
  /// The direct reason for drawing a share of the public components: these two columns are closely
  /// aligned on the top and bottom of the browsing page, with equal width on the left and right,
  /// forming a whole. As long as you write a color match on both sides, there will be color
  /// differences at the seams (the black of the operation bar `getAmoledSurface` + the black of the
  /// translucent glass on the bottom bar were stacked together, looking like "a base plate + a
  /// capsule").
  ///
  /// `attached` (0..1) Controls the top stroke and top highlight: when splicing with the operation
  /// bar, there should not be a second stroke at the seam (two 0.6px will form a bright line of
  /// about 1.2px), and the entire panel should only receive light once at the top of the operation
  /// bar.
  Widget _buildGlassContainer(BorderRadius shape, double attached) {
    if (!widget.showGlassPlate) return _buildCapsuleOutline(shape, attached);
    return LiquidGlassPanel(
      borderRadius: shape,
      topBorderOpacity: 1 - attached,
      highlightOpacity: 1 - attached,
      surfaceOpacity: widget.opacity,
    );
  }

  /// Capsule base color + stroke (**no blur, no top highlight**), recipe in [LiquidBarSurface].
  ///
  /// It shares the same component as the operation bar of the browsing page. When assembled into
  /// the "bottom console", the background colors of the two sections are the same bit by bit; in
  /// the splicing state ([attached] → 1), the top edge stroke is closed to avoid the formation of
  /// bright lines at the seams.
  Widget _buildCapsuleOutline(BorderRadius shape, double attached) {
    return LiquidBarSurface(
      borderRadius: shape,
      topBorderOpacity: 1 - attached,
      // issue #42: Opacity adjustment must fall on the base plate that the user actually sees -
      // Home 4-tab and go to showGlassPlate:false, you will see this right here.
      opacity: widget.opacity,
    );
  }

  /// The only sliding capsule indicator. The liquid look and feel all comes from three quantities
  /// here: position/bulge/velocity deformation.
  Widget _buildIndicator(double inner) {
    final presence = _presence.value.clamp(0.0, 1.0);
    // Unselected: The entire area is not drawn (no shadows are left). The threshold is set to 0.001 to completely eliminate the frame at the end of the spring.
    if (presence <= 0.001) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final maxIndex = (widget.itemCount - 1).toDouble();
    final position = _position.value.clamp(0.0, maxIndex);
    final press = _press.value.clamp(0.0, 1.5);

    // Speed normalization: divide upstream by (number of endpoints - 1) and treat "every 10 units" as 1 ⇒ divided by 10.
    final span = math.max(1, widget.itemCount - 1);
    final v = (_position.velocity / span) / 10;

    // Basic amplification (pressing the bulge); the spring coefficients of the two axes are different, and the X slightly overshoots, which is "elastic" to the naked eye.
    final base = 1 + (kLiquidPressScale - 1) * press;
    // When moving quickly, it will be stretched horizontally and flattened vertically; when moving in the opposite direction, the opposite is true.
    final scaleX = base / (1 - (v * 0.75).clamp(-0.2, 0.2));
    final scaleY = base * (1 - (v * 0.25).clamp(-0.2, 0.2));
    // Slight scaling when fading in/out: like "inflating" when appearing, like "deflating" when exiting, more suitable for liquids than pure transparency.
    final appear = 0.88 + 0.12 * presence;

    final left = kLiquidInset + position * _tabWidth;
    return Stack(
      children: [
        Positioned(
          left: left,
          top: kLiquidInset,
          width: _tabWidth,
          height: inner,
          child: Opacity(
            opacity: presence,
            child: Transform.scale(
              scaleX: scaleX * appear,
              scaleY: scaleY * appear,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  // Neutral glass, not primary color: Primary color only appears on icon/text.
                  color: scheme.onSurface.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(inner / 2),
                  border: Border.all(
                    color: scheme.onSurface.withValues(alpha: 0.06),
                    width: 0.5,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildItems() {
    final press = _press.value.clamp(0.0, 1.5);
    final scale = 1 + (kLiquidIconPressScale - 1) * press;
    return Transform.scale(
      scale: scale,
      child: Row(
        children: [
          for (var i = 0; i < widget.itemCount; i++)
            Expanded(
              child: Semantics(
                button: true,
                selected: i == widget.selectedIndex,
                // Forensic probe: Record the moment of "press" (2026-11-27).
                //
                // ⚠️ Listener must be placed **outside** of GestureDetector: inner layer
                // GestureDetector uses HitTestBehavior.opaque, and the hit test is in it
                // It terminates there, and the Listener placed inside it cannot receive pointer events.
                // The outer Listener defaults to deferToChild, which does not affect the child's hits and gestures.
                child: Listener(
                  onPointerDown: (event) =>
                      TapLatencyProbe.markControlDown(event, i),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _handleTap(i),
                    onLongPressDown: widget.onLongPressItem == null
                        ? null
                        : (_) {
                            // Evidence collection: `onLongPressDown` is triggered at the moment when the recognizer receives down.
                            // Nothing to do with dead lines/arena/slop.
                            // There is this ⇒ recognizer in the hit path, the problem is in the dead line/arena;
                            // None ⇒ Your finger is not on a control with a long press recognizer.
                            WebdavDebugLog.logAlways(
                              '[tap] Long press (bottom bar) slot=$i',
                            );
                          },
                    onLongPress: widget.onLongPressItem == null
                        ? null
                        : () {
                            // Forensics: Are long-press recognizers really winning the gesture arena?
                            // Users reported that "all buttons that support long presses are unresponsive".
                            // The bottom column is one of the must-check items.
                            WebdavDebugLog.logAlways(
                              '[tap] Long press on the bottom bar slot=$i',
                            );
                            widget.onLongPressItem!(i);
                          },
                    child: Center(
                      child: widget.itemBuilder(
                        context,
                        i,
                        i == widget.selectedIndex,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
