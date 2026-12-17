import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/preferences_service.dart';
import '../../core/icon_fonts/broken_icons.dart';

/// A lightweight global registry for the "suspended position" of the clipboard capsule.
///
/// Why not put it in the FileManagerProvider: every move during dragging will change the position,
/// and putting the provider will trigger the reconstruction of the entire browsing page (see the
/// diagnosis of BuildTriggerCounter). An independent ValueNotifier is used here, and only the
/// capsule and its Overlay layer are reconstructed.
///
/// The position is distinguished by scope: single (single window) / pane0 / pane1 (double window
/// left and right). The value is "the local coordinates of the center point relative to the upper
/// left corner of the window area to which it belongs". Just clamp after the window size changes.
class ClipboardFabPositionStore {
  ClipboardFabPositionStore._();
  static final ClipboardFabPositionStore instance =
      ClipboardFabPositionStore._();

  final ValueNotifier<Map<String, Offset>> notifier =
      ValueNotifier<Map<String, Offset>>(<String, Offset>{});

  /// Has it been restored from disk? Loading is uniformly triggered by
  /// FloatingClipboardChip.didChangeDependencies (before build), avoiding dependence on main()
  /// startup timing and avoiding notifier changes during build. 2026-12-04 The measured location is
  /// lost after restarting. The root cause is that it only writes but does not read - save is
  /// called, but PreferencesService.getClipboardFabPosition has never been called in the entire
  /// project.
  bool _loaded = false;
  static const List<String> _allScopes = <String>['single', 'pane0', 'pane1'];

  /// Restore the floating position of all scopes from SharedPreferences (read-only, no write back
  /// to disk).
  void loadFromPrefs() {
    if (_loaded) return;
    _loaded = true;
    final restored = <String, Offset>{};
    for (final scope in _allScopes) {
      final pos = PreferencesService.getClipboardFabPosition(scope);
      if (pos != null) restored[scope] = pos;
    }
    if (restored.isEmpty) return;
    notifier.value = restored;
  }

  /// ⚠️ There is no lazy loading here: get() is called in the build. If notifier.value is modified
  /// at this time, the setState of the listener will be triggered during the build (Flutter reports
  /// an error). Loading unity is done at FloatingClipboardChip.didChangeDependencies (before
  /// build).
  Offset? get(String scope) => notifier.value[scope];

  /// [persist]=false is used for temporary updates during the dragging process (without writing to
  /// the disk); when you let go, use the default persist=true to adjust the disk again.
  void set(String scope, Offset? pos, {bool persist = true}) {
    loadFromPrefs();
    final next = Map<String, Offset>.from(notifier.value);
    if (pos == null) {
      next.remove(scope);
    } else {
      next[scope] = pos;
    }
    notifier.value = next;
    if (persist) {
      PreferencesService.saveClipboardFabPosition(scope, pos);
    }
  }
}

/// The appearance of the clipboard capsule (shared by single window/double window/floating state)
/// ensures that the three styles do not drift.
class ClipboardChipFace extends StatelessWidget {
  final String label;
  final bool isCut;
  final double maxLabelWidth;
  final EdgeInsets margin;

  const ClipboardChipFace({
    super.key,
    required this.label,
    required this.isCut,
    required this.maxLabelWidth,
    this.margin = EdgeInsets.zero,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = isCut ? Colors.orange : theme.colorScheme.primary;
    final foreground = isCut ? Colors.white : theme.colorScheme.onPrimary;
    return Container(
      height: 22,
      margin: margin,
      padding: const EdgeInsets.symmetric(horizontal: 7),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(11),
        // Close to solid color: When hovering above the file list, the underlying text will not be revealed.
        color: color.withValues(alpha: 0.92),
        border: Border.all(color: color, width: 0.5),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.18),
            blurRadius: 4,
            offset: const Offset(0, 1),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isCut ? Broken.scissor : Broken.clipboard,
            size: 11,
            color: foreground,
          ),
          const SizedBox(width: 3),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxLabelWidth),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.bold,
                color: foreground,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

/// You can press and hold the clipboard button to drag and float it anywhere in the window area.
///
/// Usage: Replace the `GestureDetector + Container` capsule in the original top bar and pass in the
/// [boundaryKey] (RenderBox) in the content area of the corresponding window. Under dual windows,
/// each PaneBrowser passes its own root node key - clamp uses the real boundary of the RenderBox,
/// so the left window button can never cross the center seam and enter the right window, and vice
/// versa.
///
/// ⚠️ Use Overlay for the floating layer, and never change the Column of the browsing page body to
/// Stack: Historically, doing so resulted in the entire list being blank after dual-window copying
/// (see WORKLOG 2026-09-28).
class FloatingClipboardChip extends StatefulWidget {
  /// Location isolation scope: single/pane0/pane1
  final String scope;

  /// The window area to which it belongs (single window = browsing content area, dual windows =
  /// respective PaneBrowser root nodes)
  final GlobalKey boundaryKey;

  final String label;
  final bool isCut;
  final double maxLabelWidth;
  final EdgeInsets margin;
  final VoidCallback onTap;

  /// Whether the current page is in the foreground. Hide the floating layer when leaving the
  /// browsing page to prevent it from covering the category page/settings page.
  final bool visible;

  const FloatingClipboardChip({
    super.key,
    required this.scope,
    required this.boundaryKey,
    required this.label,
    required this.isCut,
    required this.maxLabelWidth,
    required this.onTap,
    this.visible = true,
    this.margin = EdgeInsets.zero,
  });

  @override
  State<FloatingClipboardChip> createState() => _FloatingClipboardChipState();
}

class _FloatingClipboardChipState extends State<FloatingClipboardChip> {
  OverlayEntry? _entry;
  final GlobalKey _dockChipKey = GlobalKey();
  final GlobalKey _floatChipKey = GlobalKey();

  /// The offset of the pressed point relative to the upper left corner of the capsule; used to keep
  /// the grab point from jumping when dragging.
  Offset? _grab;
  Size? _chipSize;

  /// The temporary center point (local coordinates) of the drag. Do not write store during dragging
  /// - otherwise the build will remove the dock button from the tree and the ongoing long press
  /// gesture will be lost. Write store only after letting go.
  Offset? _dragPos;
  bool _dragging = false;
  FileManagerProvider? _provider;

  Rect get _boundary {
    final ctx = widget.boundaryKey.currentContext;
    final ro = ctx?.findRenderObject();
    if (ro is RenderBox && ro.hasSize) {
      return ro.localToGlobal(Offset.zero) & ro.size;
    }
    return Offset.zero & MediaQuery.sizeOf(context);
  }

  @override
  void initState() {
    super.initState();
    ClipboardFabPositionStore.instance.notifier.addListener(_onStoreChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _provider = context.read<FileManagerProvider>();
    // Complete disk recovery before build: At this point the PreferencesService has been init(main.dart in
    // await before runApp), and do not modify the notifier during build to avoid setState during build.
    ClipboardFabPositionStore.instance.loadFromPrefs();
    // At this point the inherited widget is available and Overlay.of(context) is safe.
    _syncEntry();
  }

  @override
  void didUpdateWidget(covariant FloatingClipboardChip old) {
    super.didUpdateWidget(old);
    _syncEntry();
  }

  @override
  void dispose() {
    ClipboardFabPositionStore.instance.notifier.removeListener(_onStoreChanged);
    _entry?.remove();
    _entry = null;
    if (_dragging) _provider?.setFileDragInteracting(false);
    super.dispose();
  }

  void _onStoreChanged() {
    _syncEntry();
    if (mounted) setState(() {});
  }

  /// There are two situations when a floating layer is needed: the floating position has been
  /// saved, or the dragging (temporary position) is in progress.
  void _syncEntry() {
    if (!mounted) return;
    final pos = _dragging ? _dragPos : ClipboardFabPositionStore.instance.get(widget.scope);
    if (pos == null || !widget.visible) {
      _entry?.remove();
      _entry = null;
      return;
    }
    if (_entry == null) {
      _entry = OverlayEntry(builder: _buildFloatingChip);
      Overlay.of(context).insert(_entry!);
    } else {
      _entry!.markNeedsBuild();
    }
  }

  Widget _face() => ClipboardChipFace(
        label: widget.label,
        isCut: widget.isCut,
        maxLabelWidth: widget.maxLabelWidth,
        margin: widget.margin,
      );

  @override
  Widget build(BuildContext context) {
    final saved = ClipboardFabPositionStore.instance.get(widget.scope);
    // ⚠️ The dock capsule must always maintain the Align + GestureDetector structure (fixed in 2026-12-04):
    // The previous suspended state directly returned to SizedBox.shrink(), and removed the entire layer in the top bar Stack.
    // This causes the entire "Folder/File Count" line in the same Stack to disappear, leaving a rectangular blank area.
    // Now when dragging/floating, only the dock will be made transparent and the AbsorbPointer will be made (invisible and not clickable).
    // The real visible button is in the Overlay, and there is still only that one button on the screen.
    final hidden = _dragging || saved != null;
    final chip = GestureDetector(
      key: _dockChipKey,
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onLongPressStart: (d) => _startDrag(d.globalPosition, _dockChipKey),
      onLongPressMoveUpdate: (d) => _moveDrag(d.globalPosition),
      onLongPressEnd: (_) => _endDrag(),
      onLongPressCancel: () => _endDrag(),
      child: _face(),
    );
    return Align(
      alignment: Alignment.centerRight,
      child: hidden
          ? AbsorbPointer(absorbing: true, child: Opacity(opacity: 0, child: chip))
          : chip,
    );
  }

  Widget _buildFloatingChip(BuildContext context) {
    final pos = _dragging ? _dragPos : ClipboardFabPositionStore.instance.get(widget.scope);
    if (pos == null) {
      return const Positioned(left: 0, top: 0, child: SizedBox.shrink());
    }
    final rect = _boundary;
    // Give priority to real-time size: the capsule width will change after the label changes to avoid positioning out of bounds.
    final liveBox = _floatChipKey.currentContext?.findRenderObject() as RenderBox?;
    final size = (liveBox != null && liveBox.hasSize)
        ? liveBox.size
        : (_chipSize ?? const Size(88, 22));
    // After restarting recovery/window size change, the old coordinates may fall outside the current boundary, clamp first and then position.
    // In this way, after switching from a single window to dual windows, or changing devices/rotating the screen, the button will still remain in the window to which it belongs.
    final safe = _clampToBoundary(pos, rect, size);
    final left = rect.left + safe.dx - size.width / 2;
    final top = rect.top + safe.dy - size.height / 2;
    return Positioned(
      left: left,
      top: top,
      child: GestureDetector(
        key: _floatChipKey,
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onLongPressStart: (d) => _startDrag(d.globalPosition, _floatChipKey),
        onLongPressMoveUpdate: (d) => _moveDrag(d.globalPosition),
        onLongPressEnd: (_) => _endDrag(),
        onLongPressCancel: () => _endDrag(),
        child: Material(
          color: Colors.transparent,
          child: _face(),
        ),
      ),
    );
  }

  void _startDrag(Offset globalPosition, GlobalKey chipKey) {
    final box = chipKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final topLeft = box.localToGlobal(Offset.zero);
    _grab = globalPosition - topLeft;
    _chipSize = box.size;
    _dragging = true;
    _dragPos = topLeft + box.size.center(Offset.zero) - _boundary.topLeft;
    _provider?.setFileDragInteracting(true);
    _syncEntry();
    setState(() {});
  }

  void _moveDrag(Offset globalPosition) {
    if (!_dragging || _grab == null || _chipSize == null) return;
    final rect = _boundary;
    final size = _chipSize!;
    final center = globalPosition - _grab! + size.center(Offset.zero) -
        rect.topLeft;
    _dragPos = _clampToBoundary(center, rect, size);
    _syncEntry();
  }

  /// Limit the "center point relative to the upper left corner of the rect" to within the bounds
  /// (including capsule half-width/height + 2px padding).
  Offset _clampToBoundary(Offset center, Rect rect, Size size) {
    final halfW = size.width / 2;
    final halfH = size.height / 2;
    const pad = 2.0;
    return Offset(
      _clamp(center.dx, halfW + pad, rect.width - halfW - pad),
      _clamp(center.dy, halfH + pad, rect.height - halfH - pad),
    );
  }

  void _endDrag() {
    if (!_dragging) return;
    final pos = _dragPos;
    _dragging = false;
    _dragPos = null;
    _grab = null;
    _provider?.setFileDragInteracting(false);
    if (pos == null) {
      _syncEntry();
      setState(() {});
      return;
    }
    if (pos.dy <= 30) {
      // Drag back to the top status bar area and release = reset to the original position of the top bar.
      ClipboardFabPositionStore.instance.set(widget.scope, null);
    } else {
      // Let go and save it to disk (during the dragging process, it is only in the memory state and does not write to the disk).
      ClipboardFabPositionStore.instance.set(widget.scope, pos);
    }
    _syncEntry();
    if (mounted) setState(() {});
  }

  static double _clamp(double value, double min, double max) {
    if (max < min) return min;
    return value.clamp(min, max).toDouble();
  }
}
