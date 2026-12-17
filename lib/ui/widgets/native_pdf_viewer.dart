import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

/// A native paginated viewer for the big PDF.
///
/// Call the Android native `PdfRenderer` through the `com.n1g31.z3nf113/pdf_renderer` channel, and
/// render each page into PNG (see MainActivity.kt) in the **background thread** (see
/// MainActivity.kt). This Widget is only responsible for displaying these images on demand. In this
/// way, no matter how big PDF is, the Flutter main thread is always idle and input distribution
/// does not time out → ANR crashes caused by Syncfusion synchronization parsing will no longer
/// occur.
///
/// Compared with the built-in Syncfusion viewer, there is no text selection/search/thumbnail
/// navigation here. It only does "viewing pictures page by page". It is positioned as a safe and
/// comprehensive viewing solution for large files.
class NativePdfViewer extends StatefulWidget {
  final String filePath;
  final VoidCallback? onOpenExternal;

  const NativePdfViewer({
    super.key,
    required this.filePath,
    this.onOpenExternal,
  });

  @override
  State<NativePdfViewer> createState() => _NativePdfViewerState();
}

class _NativePdfViewerState extends State<NativePdfViewer> {
  static const _channel = MethodChannel('com.n1g31.z3nf113/pdf_renderer');

  int? _pageCount;
  bool _failed = false;
  final Map<int, String> _rendered = {};
  final Set<int> _rendering = {};
  int _visiblePage = 0;

  /// Whether it is in a zoomed-in state (any page scale>1). Disable ListView vertical scrolling
  /// when zooming in, and turn on InteractiveViewer's panEnabled, so that a single finger can pan
  /// the enlarged page without conflicting with the "turn to the next page" scrolling; restore
  /// ListView scrolling when retracting 1x.
  bool _isZoomed = false;

  /// The magnification of the latest zoom gesture (only recorded in onInteractionUpdate, **does not
  /// trigger reconstruction**).
  double _lastScale = 1.0;

  /// The number of pointers currently pressed (used to recognize pinch-to-zoom gestures).
  int _activePointers = 0;

  /// Whether two-finger press (≥2 pointers) is detected. When true, immediately turn off the
  /// vertical scrolling of the ListView, allowing the InteractiveViewer's zooming gesture to be
  /// exclusive - otherwise, when the second finger is pressed slower, the outer scroll recognizer
  /// will have taken over first, the arena will be closed, and the zooming will never start again.
  bool _multiTouchZoom = false;

  @override
  void initState() {
    super.initState();
    _loadPageCount();
  }

  Future<void> _loadPageCount() async {
    try {
      final count =
          await _channel.invokeMethod<int>('pageCount', {'path': widget.filePath});
      if (!mounted) return;
      setState(() => _pageCount = count ?? 0);
    } catch (e) {
      if (!mounted) return;
      setState(() => _failed = true);
    }
  }

  Future<void> _renderPage(int index) async {
    if (_rendered.containsKey(index) || _rendering.contains(index)) return;
    _rendering.add(index);
    try {
      final width = (MediaQuery.of(context).size.width *
              MediaQuery.of(context).devicePixelRatio)
          .toInt()
          .clamp(600, 2000);
      final path = await _channel.invokeMethod<String>('renderPage', {
        'path': widget.filePath,
        'index': index,
        'width': width,
      });
      if (!mounted) return;
      setState(() => _rendered[index] = path ?? '__error__');
    } catch (e) {
      if (!mounted) return;
      setState(() => _rendered[index] = '__error__');
    } finally {
      _rendering.remove(index);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);

    if (_failed) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.broken_image_outlined, size: 48),
              const SizedBox(height: 12),
              Text(
                l10n.msg_pdf_large_render_failed,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
              if (widget.onOpenExternal != null)
                FilledButton.icon(
                  onPressed: widget.onOpenExternal,
                  icon: const Icon(Icons.open_in_new_rounded),
                  label: Text(l10n.msg1d93c30b),
                ),
            ],
          ),
        ),
      );
    }

    if (_pageCount == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_pageCount == 0) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.picture_as_pdf_rounded, size: 48, color: Colors.grey),
              const SizedBox(height: 12),
              Text(l10n.msg_pdf_large_empty, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              if (widget.onOpenExternal != null)
                TextButton.icon(
                  onPressed: widget.onOpenExternal,
                  icon: const Icon(Icons.open_in_new_rounded),
                  label: Text(l10n.msg1d93c30b),
                ),
            ],
          ),
        ),
      );
    }

    // ⚠️ Assign local variables first and then return: Listener should be included in the outer layer. Direct inlining will make the entire subtree indent +2.
    // diff becomes a complete rewrite, covering up the real changes (see the iron rule of "Installing a new parent widget" in the memo).
    final pages = Stack(
      children: [
        NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n is ScrollUpdateNotification && n.metrics.maxScrollExtent > 0) {
              // Each item is approximately 480 height + 12 top + 12 bottom margin = 492, which is used to estimate the current viewable page.
              const itemH = 492.0;
              final idx = (n.metrics.pixels / itemH)
                  .floor()
                  .clamp(0, _pageCount! - 1);
              if (idx != _visiblePage && mounted) {
                setState(() => _visiblePage = idx);
              }
            }
            return false;
          },
          child: ListView.builder(
            // Disable vertical scrolling when zooming in (_isZoomed) to avoid translation conflicts with InteractiveViewer;
            // After retracting to the original magnification, scrolling resumes to turn pages.
            physics: (_isZoomed || _multiTouchZoom)
                ? const NeverScrollableScrollPhysics()
                : null,
            itemCount: _pageCount,
            itemBuilder: (ctx, i) {
              final p = _rendered[i];
              if (p == null) {
                // Rendering is only triggered for items that enter the view (ListView.builder has done view recycling).
                WidgetsBinding.instance.addPostFrameCallback((_) => _renderPage(i));
                return _placeholder();
              }
              if (p == '__error__') return _errorTile();
              return _pageTile(p, i);
            },
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 12,
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                '${_visiblePage + 1} / $_pageCount',
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
          ),
        ),
      ],
    );

    // Two-finger pinch priority: Once ≥2 pointers are detected, vertical scrolling of ListView will be turned off immediately.
    // Otherwise, when the second finger is pressed slower, the outer scroll recognizer has taken over first and the arena is closed.
    // Zooming can no longer be started, and the symptom is "you need to slide two fingers quickly to zoom in, and long press with two fingers to slide will fail."
    // After the pointer is fully lifted, scrolling resumes to turn pages.
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onPointerDown,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      child: pages,
    );
  }

  void _onPointerDown(PointerDownEvent _) {
    _activePointers++;
    if (_activePointers >= 2 && !_multiTouchZoom) {
      setState(() => _multiTouchZoom = true);
    }
  }

  void _onPointerUp(PointerUpEvent _) => _releasePointer();

  void _onPointerCancel(PointerCancelEvent _) => _releasePointer();

  void _releasePointer() {
    if (_activePointers > 0) _activePointers--;
    if (_activePointers < 2 && _multiTouchZoom) {
      setState(() => _multiTouchZoom = false);
    }
  }

  Widget _placeholder() => Container(
        height: 480,
        margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: Colors.black12,
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Center(child: CircularProgressIndicator()),
      );

  Widget _errorTile() => Container(
        height: 200,
        margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: Colors.black12,
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Center(child: Icon(Icons.broken_image_outlined)),
      );

  Widget _pageTile(String path, int i) => Container(
        margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(8),
          boxShadow: const [
            BoxShadow(color: Colors.black26, blurRadius: 6, offset: Offset(0, 2)),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: InteractiveViewer(
            // Zoom with two fingers pinch (scaleEnabled always true). Zoom state _isZoomed **Gesture only
            // Update at the end (onInteractionEnd); never setState in onInteractionUpdate
            // ——Otherwise, rebuilding the ListView every frame will interrupt the ongoing zoom gesture, causing "bounce after pinching",
            // The performance is that the amplification is invalid. After zooming in, panEnabled=true, you can pan the zoomed page with one finger;
            // Retracting to the original size restores ListView vertical scrolling.
            minScale: 1.0,
            maxScale: 5.0,
            scaleEnabled: true,
            panEnabled: _isZoomed,
            onInteractionUpdate: (d) {
              // Only the magnification is recorded and reconstruction is not triggered, ensuring that the zoom gesture continues without interruption.
              _lastScale = d.scale;
            },
            onInteractionEnd: (_) {
              final z = _lastScale > 1.02;
              if (z != _isZoomed && mounted) setState(() => _isZoomed = z);
            },
            child: Image.file(
              File(path),
              fit: BoxFit.fitWidth,
              filterQuality: FilterQuality.medium,
            ),
          ),
        ),
      );
}
