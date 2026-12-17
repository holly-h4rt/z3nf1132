import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import '../../core/icon_fonts/broken_icons.dart';
import '../../services/image_edit_service.dart';
import '../../services/image_metadata_service.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

enum _EditorTab { adjust, draw, filters, resize, rotate, crop, strip }

enum _CropDragMode { none, move, tl, tr, bl, br }

enum _Corner { tl, tr, bl, br }

enum _DrawTool { pen, text, rect, ellipse, line, arrow, mosaic }

class ImageEditorScreen extends StatefulWidget {
  final String imagePath; // local file path

  const ImageEditorScreen({super.key, required this.imagePath});

  @override
  State<ImageEditorScreen> createState() => _ImageEditorScreenState();
}

class _ImageEditorScreenState extends State<ImageEditorScreen> {
  final ImageEditService _service = ImageEditService.instance;

  Uint8List? _bytes;
  ImageEditInfo? _info;
  bool _loading = true;
  bool _unsupported = false;

  ImageEditParams _params = const ImageEditParams();
  Uint8List? _previewBytes;
  bool _processing = false;
  bool _previewDirty = false; // There is a new request in the calculation, and it will be chased after it is completed (latest-wins)
  // Saved flag: Exit after successful saving without popping up the confirmation box.
  bool _saved = false;

  /// Are there any unsaved edits: There are changes in parameters (including submitted
  /// cropping/zooming/filters, etc.), or an unsubmitted cropping box has been dragged in the Crop
  /// tab. No modifications/saved returns false.
  bool get _hasUnsavedEdits =>
      !_saved &&
      (_params.hasChanges ||
          (_cropTabActive &&
              _cropRect != null &&
              (_cropRect!.left > 0.001 ||
                  _cropRect!.top > 0.001 ||
                  _cropRect!.right < 0.999 ||
                  _cropRect!.bottom < 0.999)));

  _EditorTab _tab = _EditorTab.adjust;
  bool get _cropTabActive => _tab == _EditorTab.crop;

  // Top bar "Recall": parameter snapshot stack (ImageEditParams is immutable, directly stored as a reference)
  final List<_EditSnapshot> _undoStack = [];
  static const int _maxUndo = 100;
  // Editing state when entering the current tab: "Cancel" in the top bar returns to this state (only undoes changes in this tab)
  _EditSnapshot _tabEntry = const _EditSnapshot(ImageEditParams(), 90);
  // Crop ratio currently selected (null = free)
  double? _selectedAspect;

  // Crop interaction (normalized 0..1, relative to the original image)
  Rect? _cropRect;
  _CropDragMode _dragMode = _CropDragMode.none;
  Offset _dragStartNorm = Offset.zero;
  Rect _dragStartRect = Rect.zero;

  // Preview display area (for gesture coordinate mapping)
  Rect _displayRect = Rect.zero;

  // ---- Drawing status (strokes stored in _params.drawStrokes, undo/cancel/reset automatic overwriting) ----
  _DrawTool _drawTool = _DrawTool.pen;
  int _drawColor = 0xFF000000;
  double _drawWidthSlider = 5; // Slider value 1..20
  double get _drawWidth => _drawWidthSlider / 1000; // Normalized line width
  bool get _drawTabActive => _tab == _EditorTab.draw;
  // Stroke in progress (normalized to 0..1, relative to final display); merged into _params.drawStrokes after letting go
  List<Offset>? _draftPoints; // pen/mosaic point sequence
  Offset? _draftStart; // line/rect/ellipse/arrow starting point
  Offset? _draftEnd; // line/rect/ellipse/arrow Current end point
  // Object-based editing (rect/ellipse/text): The content drawn by these tools exists as a selectable object
  // In drawStrokes (x/y/w/h/angle normalization), selection box scaling/rotation/movement/secondary editing is supported.
  int _selIndex = -1; // The index of the selected object in drawStrokes (-1 = None)
  bool _objWidthPending = false; // The slider is modifying the selected object. When you let go, it will be entered into the undo stack and recalculated.
  // Automatically hide the auxiliary box: on by default, only the object display area box/handle/off is selected, and the other objects only draw graphics/text
  bool _autoHideBoxes = true;
  // Object unique id sequence: Text in-place editing is submitted asynchronously (rendering PNG), during which the list may
  // Additions and deletions cause subscript drift. Use id to address the editing target to avoid writing the wrong object.
  int _objIdSeq = 0;
  // Text in-place editing: -1 = new text, >=0 = object id being edited
  int _textEditTargetId = -1;
  _TextEditDraft? _textEditing; // non-null = typing in place
  // Text font style (bold/italic/underline), applied to current input, new and selected text objects
  bool _textBold = false;
  bool _textItalic = false;
  bool _textUnderline = false;
  bool _objDragActive = false; // Whether the object is being dragged (move/zoom/rotate)
  bool _objDragIsHandle = false; // Whether the drag starts from the handle (true=zoom rotation)
  Offset _objDragStartNorm = Offset.zero; // Drag starting point (normalized)
  Rect _objDragStartRect = Rect.zero; // Object rectangle when dragging starts (normalized)
  double _objDragStartAngle = 0; // Object angle when dragging starts (degrees)
  Rect? _objDraftRect; // Real-time rectangle during dragging (normalized)
  double _objDraftAngle = 0; // Real-time angle during dragging (degrees)
  static const List<int> _paletteColors = [
    0xFF000000, // black
    0xFFFFFFFF, // white
    0xFFD32F2F, // red
    0xFFF57C00, // orange
    0xFFFBC02D, // yellow
    0xFF388E3C, // green
    0xFF1976D2, // blue
    0xFF7B1FA2, // purple
  ];

  int _quality = 90;
  bool get _isPng => _info?.format == 'PNG';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final file = File(widget.imagePath);
      final bytes = await file.readAsBytes();
      final info = await _service.readInfo(bytes);
      if (!mounted) return;
      setState(() {
        _bytes = bytes;
        _info = info;
        _loading = false;
        _cropRect = Rect.fromLTRB(0, 0, 1, 1);
      });
      _recomputePreview();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _unsupported = true;
      });
    }
  }

  Future<void> _recomputePreview() async {
    if (_bytes == null || _info == null) return;
    // Mark to be recalculated (latest-wins) while the calculation is in progress, and chase once after completion to avoid continuous operations.
    // (Such as dragging/zooming objects and submitting them multiple times) causes the preview to stop at the old image and the interface to look like "frozen".
    if (_processing) {
      _previewDirty = true;
      return;
    }
    // "Clear metadata only" and no other visual editing: the pixels remain unchanged and the original image is displayed directly.
    // Avoid unnecessary re-encoding (re-encoding will lose image quality and make the preview inconsistent with the actual save).
    if (_params.stripOnly && !_params.hasVisualChanges) {
      setState(() {
        _previewBytes = _bytes;
        _processing = false;
      });
      return;
    }
    setState(() => _processing = true);
    var paramsForPreview = _cropTabActive
        ? _params.copyWith(cropX: null, cropY: null, cropW: null, cropH: null)
        : _params;
    if (_drawTabActive) {
      // Drawing tab: Rectangle/ellipse/text objects are drawn in real time by the canvas painter, and the background image
      // Only brushes/mosaics/line segments/arrows are rendered, no afterimages of old positions are left when dragging/scaling objects.
      paramsForPreview = paramsForPreview.copyWith(
        drawStrokes: paramsForPreview.drawStrokes.where((s) {
          final t = s['tool'] as String?;
          return t != 'rect' && t != 'ellipse' && t != 'text';
        }).toList(),
      );
    }
    try {
      final out = await _service.edit(
        _bytes!,
        paramsForPreview,
        quality: _quality,
        preview: true,
        isPng: _isPng,
      );
      if (!mounted) return;
      setState(() {
        _previewBytes = out;
        _processing = false;
      });
      if (_previewDirty) {
        _previewDirty = false;
        _recomputePreview();
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _processing = false);
      if (_previewDirty) {
        _previewDirty = false;
        _recomputePreview();
      }
    }
  }

  void _schedulePreview() {
    _recomputePreview();
  }

  // ---- Top bar operations: Undo/Reset/Cancel/Confirm (valid for all tabs) ----

  /// Undo the push on the stack: Called before each parameter modification, saving the complete
  /// state before modification. At the same time, the saved flag is reset - when new modifications
  /// are made after saving, re-confirmation is required to exit.
  void _pushUndo() {
    _saved = false;
    _undoStack.add(_EditSnapshot(_params, _quality));
    if (_undoStack.length > _maxUndo) _undoStack.removeAt(0);
  }

  /// Revert to a certain state (withdraw/unshare): synchronize parameters, quality, crop box and
  /// size input box.
  void _restore(_EditSnapshot s) {
    setState(() {
      _params = s.params;
      _quality = s.quality;
      if (s.params.cropX != null) {
        _cropRect = Rect.fromLTWH(
          s.params.cropX!,
          s.params.cropY!,
          s.params.cropW!,
          s.params.cropH!,
        );
      } else {
        _cropRect = Rect.fromLTRB(0, 0, 1, 1);
      }
      _selectedAspect = null; // After restoration, the proportional selected state is returned to "freedom"
      _selIndex = -1; // The parameters have been restored and the old selected subscript may be invalid.
      _objDraftRect = null;
      _objDragActive = false;
      _disposeTextEdit();
      _widthCtrl.text = (s.params.targetWidth ?? _info?.width ?? 0).toString();
      _heightCtrl.text = (s.params.targetHeight ?? _info?.height ?? 0)
          .toString();
    });
    _recomputePreview();
  }

  /// Undo: Return to the state before the last modification.
  void _undoEdit() {
    if (_undoStack.isEmpty) return;
    _restore(_undoStack.removeLast());
  }

  /// Silently close in-place input (without submitting content): controller/focus is released
  /// together.
  void _disposeTextEdit() {
    _textEditing?.ctrl.dispose();
    _textEditing?.focus.dispose();
    _textEditing = null;
    _textEditTargetId = -1;
  }

  /// Reset: Restore the parameters of the current tab to default (modifications of other tabs are
  /// retained).
  void _resetTab() {
    _pushUndo();
    switch (_tab) {
      case _EditorTab.adjust:
        _params = _params.copyWith(
          brightness: 1.0,
          contrast: 1.0,
          saturation: 1.0,
        );
      case _EditorTab.filters:
        _params = _params.copyWith(filter: 'none');
      case _EditorTab.resize:
        _params = _params.copyWith(targetWidth: null, targetHeight: null);
        _quality = 90;
        _widthCtrl.text = (_info?.width ?? 0).toString();
        _heightCtrl.text = (_info?.height ?? 0).toString();
      case _EditorTab.rotate:
        _params = _params.copyWith(
          rotateAngle: 0,
          flipHorizontal: false,
          flipVertical: false,
        );
      case _EditorTab.crop:
        _cropRect = Rect.fromLTRB(0, 0, 1, 1);
        _selectedAspect = null;
        _params = _params.copyWith(
          cropX: null,
          cropY: null,
          cropW: null,
          cropH: null,
        );
      case _EditorTab.draw:
        _draftPoints = null;
        _draftStart = null;
        _draftEnd = null;
        _selIndex = -1;
        _objDraftRect = null;
        _objDragActive = false;
        _objWidthPending = false;
        _disposeTextEdit();
        _params = _params.copyWith(drawStrokes: const []);
      case _EditorTab.strip:
        _params = _params.copyWith(stripOnly: false);
    }
    setState(() {});
    _recomputePreview();
  }

  /// Cancel: Undo all changes since entering the current tab (revert to the snapshot when
  /// entering).
  void _cancelTab() {
    _restore(_tabEntry);
  }

  /// OK: Complete the current tab - the cropping page submits the cropping box, and the other pages
  /// accept the current parameters and return to the "Adjustment" homepage.
  void _confirmTab() {
    if (_tab == _EditorTab.crop) {
      _confirmCrop();
    } else if (_tab != _EditorTab.adjust) {
      _switchTab(_EditorTab.adjust);
    }
  }

  void _commitCropIfNeeded() {
    if (_cropTabActive) {
      // Write the cropping frame into parameters when exiting the cropping page (only push into the recall stack when the cropping parameters actually change)
      final r = _cropRect;
      final Rect? next =
          (r != null &&
              (r.left > 0.001 ||
                  r.top > 0.001 ||
                  r.right < 0.999 ||
                  r.bottom < 0.999))
          ? r
          : null;
      final Rect? committed = (_params.cropX != null)
          ? Rect.fromLTWH(
              _params.cropX!,
              _params.cropY!,
              _params.cropW!,
              _params.cropH!,
            )
          : null;
      if (next != committed) _pushUndo();
      if (next != null) {
        _params = _params.copyWith(
          cropX: next.left,
          cropY: next.top,
          cropW: next.right - next.left,
          cropH: next.bottom - next.top,
        );
      } else {
        _params = _params.copyWith(
          cropX: null,
          cropY: null,
          cropW: null,
          cropH: null,
        );
      }
    }
  }

  Future<void> _switchTab(_EditorTab tab) async {
    if (tab == _tab) return;
    _commitCropIfNeeded();
    // When cutting away the drawing tab: the text entered in place is automatically saved first (and then recorded after the submission is completed)
    // New tab snapshot to avoid "Cancel" rolling back and throwing away the text you just entered); the draft has not been submitted
    // Discard; empty text area boxes with no input content are also cleared (no visual content, no need to enter the undo stack)
    final leavingDraw = _tab == _EditorTab.draw;
    if (leavingDraw && _textEditing != null) {
      await _commitTextEdit();
      if (!mounted) return;
    }
    if (leavingDraw) {
      _draftPoints = null;
      _draftStart = null;
      _draftEnd = null;
      _selIndex = -1;
      _objDraftRect = null;
      _objDragActive = false;
      _objWidthPending = false;
      _disposeTextEdit();
      _removeEmptyTextObjects();
    }
    // Record the status when entering a new tab: "Cancel" in the top bar will undo the changes in this tab.
    _tabEntry = _EditSnapshot(_params, _quality);
    if (tab == _EditorTab.crop && _cropRect == null) {
      _cropRect = Rect.fromLTRB(0, 0, 1, 1);
    }
    setState(() => _tab = tab);
    _recomputePreview();
  }

  Rect _computeDisplayRect(Size area) {
    if (_info == null || area.isEmpty) return Rect.zero;
    final ar = _info!.width / _info!.height;
    double w, h;
    if (area.width / area.height > ar) {
      h = area.height;
      w = h * ar;
    } else {
      w = area.width;
      h = w / ar;
    }
    return Rect.fromLTWH((area.width - w) / 2, (area.height - h) / 2, w, h);
  }

  // ---- Cropping gesture ----
  void _onCropPanStart(Offset local) {
    final disp = _displayRect;
    if (disp.isEmpty || _cropRect == null) return;
    final norm = Offset(
      ((local.dx - disp.left) / disp.width).clamp(0.0, 1.0),
      ((local.dy - disp.top) / disp.height).clamp(0.0, 1.0),
    );
    const thresh = 0.06;
    final r = _cropRect!;
    if ((norm.dx - r.left).abs() < thresh && (norm.dy - r.top).abs() < thresh) {
      _dragMode = _CropDragMode.tl;
    } else if ((norm.dx - r.right).abs() < thresh &&
        (norm.dy - r.top).abs() < thresh) {
      _dragMode = _CropDragMode.tr;
    } else if ((norm.dx - r.left).abs() < thresh &&
        (norm.dy - r.bottom).abs() < thresh) {
      _dragMode = _CropDragMode.bl;
    } else if ((norm.dx - r.right).abs() < thresh &&
        (norm.dy - r.bottom).abs() < thresh) {
      _dragMode = _CropDragMode.br;
    } else if (norm.dx > r.left &&
        norm.dx < r.right &&
        norm.dy > r.top &&
        norm.dy < r.bottom) {
      _dragMode = _CropDragMode.move;
    } else {
      _dragMode = _CropDragMode.none;
    }
    _dragStartNorm = norm;
    _dragStartRect = r;
  }

  void _onCropPanUpdate(Offset local) {
    if (_dragMode == _CropDragMode.none || _cropRect == null) return;
    final disp = _displayRect;
    final norm = Offset(
      ((local.dx - disp.left) / disp.width).clamp(0.0, 1.0),
      ((local.dy - disp.top) / disp.height).clamp(0.0, 1.0),
    );
    const minS = 0.05;
    final r = _dragStartRect;
    // Lock aspect ratio when selected ratio (same set of conversion rules as _setAspect)
    final ar = (_info?.width ?? 1) / (_info?.height ?? 1);
    final locked = _selectedAspect != null;
    final wh = locked ? (_selectedAspect! / ar) : 1.0; // Normalized width/height

    Rect result;
    switch (_dragMode) {
      case _CropDragMode.move:
        final left = (r.left + (norm.dx - _dragStartNorm.dx)).clamp(
          0.0,
          1.0 - r.width,
        );
        final top = (r.top + (norm.dy - _dragStartNorm.dy)).clamp(
          0.0,
          1.0 - r.height,
        );
        result = Rect.fromLTWH(left, top, r.width, r.height);
      case _CropDragMode.tl:
        result = _resizeCorner(r, norm, ar, wh, locked, minS, _Corner.tl);
      case _CropDragMode.tr:
        result = _resizeCorner(r, norm, ar, wh, locked, minS, _Corner.tr);
      case _CropDragMode.bl:
        result = _resizeCorner(r, norm, ar, wh, locked, minS, _Corner.bl);
      case _CropDragMode.br:
        result = _resizeCorner(r, norm, ar, wh, locked, minS, _Corner.br);
      case _CropDragMode.none:
        return;
    }
    setState(() => _cropRect = result);
  }

  /// Adjust the cropping box using the opposite corner as the anchor point (maintaining proportions
  /// when dragging corners). [corners] specifies the dragged handle, and the opposite vertex serves
  /// as the immovable anchor point.
  Rect _resizeCorner(
    Rect r,
    Offset norm,
    double ar,
    double wh,
    bool locked,
    double minS,
    _Corner corner,
  ) {
    // Anchor point (opposite vertex, fixed)
    double ax, ay;
    switch (corner) {
      case _Corner.tl: // Drag to the upper left, anchor to the lower right
        ax = r.right;
        ay = r.bottom;
      case _Corner.tr: // Drag to the upper right, anchor to the lower left
        ax = r.left;
        ay = r.bottom;
      case _Corner.bl: // Drag the lower left and anchor the upper right
        ax = r.right;
        ay = r.top;
      case _Corner.br: // Drag to the lower right and anchor to the upper left
        ax = r.left;
        ay = r.top;
    }
    // The size of the drag point relative to the anchor point (taken as an absolute value)
    double nw = (norm.dx - ax).abs();
    double nh = (norm.dy - ay).abs();
    if (locked) {
      // It is expected that nw/nh = wh; the dominant dimension can fit the drag direction to avoid the two dimensions fighting each other.
      if (wh <= 1) {
        nh = nw / wh; // Width <= Height: Width dominates
      } else {
        nw = nh * wh; // Width > Height: Height dominates
      }
    }
    // Clamping: upper limit = 1 when the anchor is on the left/upper side, upper limit = anchor point value when the anchor is on the right/lower side
    final maxW = (ax == 0.0) ? 1.0 : ax;
    final maxH = (ay == 0.0) ? 1.0 : ay;
    nw = nw.clamp(minS, maxW);
    if (locked) {
      // If the dominant dimension is clamped, the other dimension will be re-corrected in proportion to ensure that the proportion is not broken.
      if (wh <= 1) {
        if (nh > maxH) {
          nh = maxH;
          nw = nh * wh;
        }
      } else {
        if (nw > maxW) {
          nw = maxW;
          nh = nw / wh;
        }
      }
    }
    nh = nh.clamp(minS, maxH);

    switch (corner) {
      case _Corner.tl:
        return Rect.fromLTRB(ax - nw, ay - nh, ax, ay);
      case _Corner.tr:
        return Rect.fromLTRB(ax, ay - nh, ax + nw, ay);
      case _Corner.bl:
        return Rect.fromLTRB(ax - nw, ay, ax, ay + nh);
      case _Corner.br:
        return Rect.fromLTRB(ax, ay, ax + nw, ay + nh);
    }
  }

  void _setAspect(double? ratio) {
    if (_cropRect == null || _info == null) return;
    if (ratio == null) {
      setState(() {
        _cropRect = Rect.fromLTRB(0, 0, 1, 1);
        _selectedAspect = null;
      });
      return;
    }
    // The "width/height" of the normalized cropping box is not equal to the "width/height" of the output pixels:
    // The normalized coordinate x corresponds to the width of the original image, and y corresponds to the height of the original image, so the output pixel ratio =
    // (crop.w * original image width) / (crop.h * original image height). To make the output ratio equal to ratio, let
    // crop.w / crop.h = ratio / original image aspect ratio.
    final ar = _info!.width / _info!.height; // Original image aspect ratio
    final wh = ratio / ar; // "Width/height" in normalized coordinates
    double w, h;
    if (wh <= 1) {
      w = wh;
      h = 1;
    } else {
      h = 1 / wh;
      w = 1;
    }
    final r = Rect.fromLTWH((1 - w) / 2, (1 - h) / 2, w, h);
    setState(() {
      _cropRect = r;
      _selectedAspect = ratio;
    });
  }

  // ---- Drawing gesture (normalized coordinates relative to the final display) ----
  Offset _toNorm(Offset local) {
    final disp = _displayRect;
    if (disp.isEmpty || disp.width <= 0 || disp.height <= 0) return Offset.zero;
    return Offset(
      ((local.dx - disp.left) / disp.width).clamp(0.0, 1.0),
      ((local.dy - disp.top) / disp.height).clamp(0.0, 1.0),
    );
  }

  Offset _normToPx(Offset n) => Offset(
    _displayRect.left + n.dx * _displayRect.width,
    _displayRect.top + n.dy * _displayRect.height,
  );

  // ---- Object editing (rect/ellipse/text is the selectable object) ----
  Rect _objNormRect(Map<String, Object> s) {
    final x = (s['x'] as num).toDouble();
    final y = (s['y'] as num).toDouble();
    final w = (s['w'] as num).toDouble();
    final h = (s['h'] as num).toDouble();
    return Rect.fromLTWH(x, y, w, h);
  }

  double _objAngle(Map<String, Object> s) =>
      (s['angle'] as num?)?.toDouble() ?? 0;

  /// The 4 vertices (normalized coordinates) of the normalized rectangle rotated clockwise by angle
  /// about the center.
  List<Offset> _rotatedNormCorners(Rect r, double angle) {
    final c = r.center;
    final a = angle * math.pi / 180;
    final ca = math.cos(a);
    final sa = math.sin(a);
    final corners = [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft];
    return corners.map((p) {
      final dx = p.dx - c.dx;
      final dy = p.dy - c.dy;
      return Offset(c.dx + dx * ca - dy * sa, c.dy + dx * sa + dy * ca);
    }).toList();
  }

  bool _pointInRotatedRect(Offset n, Rect r, double angle) {
    final pts = _rotatedNormCorners(r, angle);
    var neg = false;
    var pos = false;
    for (var i = 0; i < 4; i++) {
      final p1 = pts[i];
      final p2 = pts[(i + 1) % 4];
      final cross =
          (p2.dx - p1.dx) * (n.dy - p1.dy) - (p2.dy - p1.dy) * (n.dx - p1.dx);
      if (cross < 0) {
        neg = true;
      } else if (cross > 0) {
        pos = true;
      }
      if (neg && pos) return false;
    }
    return true;
  }

  bool _isObjectStroke(Map<String, Object> s) {
    final t = s['tool'] as String?;
    return t == 'rect' || t == 'ellipse' || t == 'text';
  }

  /// Hit detection: Returns the index of the hit object (the one drawn later is on top), -1 = None.
  /// If the selected object is being dragged (draft is valid), press draft for real-time position
  /// detection to avoid the handle and object not being able to keep up with the finger when
  /// operating again after dragging/zooming.
  int _hitObject(Offset n) {
    final strokes = _params.drawStrokes;
    for (var i = strokes.length - 1; i >= 0; i--) {
      final s = strokes[i];
      if (!_isObjectStroke(s)) continue;
      final Rect r;
      final double a;
      if (i == _selIndex && _objDraftRect != null) {
        r = _objDraftRect!;
        a = _objDraftAngle;
      } else {
        r = _objNormRect(s);
        a = _objAngle(s);
      }
      if (_pointInRotatedRect(n, r, a)) return i;
    }
    return -1;
  }

  /// Whether the close button in the upper left corner of the selected object is hit (pixel radius
  /// ~26).
  bool _hitClose(Offset n) {
    if (_selIndex < 0 || _selIndex >= _params.drawStrokes.length) return false;
    final s = _params.drawStrokes[_selIndex];
    final corners = _rotatedNormCorners(
      _objDraftRect ?? _objNormRect(s),
      _objDraftRect != null ? _objDraftAngle : _objAngle(s),
    );
    final c = _normToPx(corners[0]); // upper left corner
    return (_normToPx(n) - c).distance < 26;
  }

  /// Check whether the scaling/rotation handle in the lower right corner of the selected object is
  /// hit (pixel radius ~30, including outside the frame). The center of the handle is on the corner
  /// of the frame and half of it is outside the frame. The hit area must be expanded, otherwise the
  /// small frame will be almost impossible to drag.
  bool _hitHandle(Offset n) {
    if (_selIndex < 0 || _selIndex >= _params.drawStrokes.length) return false;
    final s = _params.drawStrokes[_selIndex];
    if (!_isObjectStroke(s)) return false;
    final corners = _rotatedNormCorners(
      _objDraftRect ?? _objNormRect(s),
      _objDraftRect != null ? _objDraftAngle : _objAngle(s),
    );
    final h = _normToPx(corners[2]); // lower right corner
    return (_normToPx(n) - h).distance < 30;
  }

  void _snapshotSel() {
    final s = _params.drawStrokes[_selIndex];
    _objDragStartRect = _objNormRect(s);
    _objDragStartAngle = _objAngle(s);
  }

  void _updateObjMove(Offset n) {
    final d = n - _objDragStartNorm;
    final r = _objDragStartRect.shift(d);
    final c = r.center;
    final nc = Offset(c.dx.clamp(0.0, 1.0), c.dy.clamp(0.0, 1.0));
    setState(() {
      _objDraftRect = Rect.fromCenter(
        center: nc,
        width: r.width,
        height: r.height,
      );
      // The movement does not change the angle, so as to avoid retaining the angle of the last zoom and rotation.
      _objDraftAngle = _objDragStartAngle;
    });
  }

  void _updateObjScaleRotate(Offset n) {
    final c = _objDragStartRect.center;
    final d0 = (_objDragStartNorm - c).distance;
    final d1 = (n - c).distance;
    final scale = d0 <= 1e-4 ? 1.0 : d1 / d0;
    final newW = (_objDragStartRect.width * scale).clamp(0.01, 2.0);
    final newH = (_objDragStartRect.height * scale).clamp(0.01, 2.0);
    final a0 = math.atan2(
      _objDragStartNorm.dy - c.dy,
      _objDragStartNorm.dx - c.dx,
    );
    final a1 = math.atan2(n.dy - c.dy, n.dx - c.dx);
    var dA = (a1 - a0) * 180 / math.pi;
    var newAngle = (_objDragStartAngle + dA) % 360;
    if (newAngle < 0) newAngle += 360;
    setState(() {
      _objDraftRect = Rect.fromCenter(center: c, width: newW, height: newH);
      _objDraftAngle = newAngle;
    });
  }

  /// Drag end: write the draft rectangle/angle back to drawStrokes and recalculate the preview.
  void _commitObjTransform() {
    final idx = _selIndex;
    final draft = _objDraftRect;
    setState(() {
      _objDragActive = false;
      _objDragIsHandle = false;
      _objDraftRect = null;
    });
    if (idx < 0 || idx >= _params.drawStrokes.length || draft == null) return;
    _pushUndo();
    final strokes = [..._params.drawStrokes];
    final s = Map<String, Object>.from(strokes[idx]);
    s['x'] = draft.left;
    s['y'] = draft.top;
    s['w'] = draft.width;
    s['h'] = draft.height;
    s['angle'] = _objDraftAngle;
    strokes[idx] = s;
    // The object is drawn in real time by the painter, and is displayed directly according to the new coordinates after submission without recalculating the background.
    setState(() => _params = _params.copyWith(drawStrokes: strokes));
  }

  void _deleteSelectedObject() => _deleteObjectAt(_selIndex);

  /// Delete the object with the specified subscript; the subscript of subsequent objects is moved
  /// forward, and the selected state is reset accordingly.
  void _deleteObjectAt(int idx) {
    if (idx < 0 || idx >= _params.drawStrokes.length) return;
    _pushUndo();
    final strokes = [..._params.drawStrokes]..removeAt(idx);
    setState(() {
      _params = _params.copyWith(drawStrokes: strokes);
      if (_selIndex == idx) {
        _selIndex = -1;
        _objDraftRect = null;
        _objDragActive = false;
      } else if (_selIndex > idx) {
        _selIndex--;
      }
    });
  }

  void _onDrawPanStart(Offset local) {
    final n = _toNorm(local);
    // 1) The handle in the lower right corner of the selected object is hit first (it is allowed to drag within ~30px outside the frame):
    // What onPanStart receives is the position when the gesture won (already 18px+ away from the pressed point),
    // In a scene with a small frame, the finger is almost certainly outside the frame, and the handle must be determined first and then inside the frame.
    if (_hitHandle(n)) {
      setState(() {
        _objDragActive = true;
        _objDragIsHandle = true;
        _objDragStartNorm = n;
        _snapshotSel();
      });
      return;
    }
    // 2) Text tool: drag to the object = select and move (you can also drag during input);
    // There is no draft in the blank space (new text is created by the "Text" button).
    if (_drawTool == _DrawTool.text) {
      final hit = _hitObject(n);
      if (hit >= 0) {
        setState(() {
          _selIndex = hit;
          _objDragActive = true;
          _objDragIsHandle = false;
          _objDragStartNorm = n;
          _snapshotSel();
        });
      }
      return;
    }
    // 3) Shape tool: When pressing an existing object (rect/ellipse/text), select it and enter Move/
    // Zoom editing (click the area box to edit), only draw new shapes in empty spaces - avoid
    // "Click old object" is misjudged as "draw new shape". pen/line/arrow/mosaic still draws new ones directly.
    final hitObj = _hitObject(n);
    if (hitObj >= 0 && _isObjectStroke(_params.drawStrokes[hitObj])) {
      if (_drawTool == _DrawTool.rect ||
          _drawTool == _DrawTool.ellipse ||
          _drawTool == _DrawTool.text) {
        setState(() {
          _selIndex = hitObj;
          _objDragActive = true;
          _objDragIsHandle = false;
          _objDragStartNorm = n;
          _snapshotSel();
        });
        return;
      }
    }
    _startShapeDraftAt(n);
  }

  /// Press without hitting an object: Starts a draft of a new shape using the current tool.
  void _startShapeDraftAt(Offset n) {
    switch (_drawTool) {
      case _DrawTool.pen:
      case _DrawTool.mosaic:
        setState(() => _draftPoints = [n]);
      case _DrawTool.line:
      case _DrawTool.rect:
      case _DrawTool.ellipse:
      case _DrawTool.arrow:
        setState(() {
          _draftStart = n;
          _draftEnd = n;
        });
      case _DrawTool.text:
        break; // The text area frame is created by the "Text" button, and dragging does not generate a draft.
    }
  }

  void _onDrawPanUpdate(Offset local) {
    final n = _toNorm(local);
    if (_objDragActive) {
      if (_objDragIsHandle) {
        _updateObjScaleRotate(n);
      } else {
        _updateObjMove(n);
      }
      return;
    }
    _updateShapeDraft(n);
  }

  /// The draft follows the finger (pen sample point/shape end point).
  void _updateShapeDraft(Offset n) {
    switch (_drawTool) {
      case _DrawTool.pen:
      case _DrawTool.mosaic:
        final pts = _draftPoints;
        if (pts == null || pts.isEmpty) return;
        final last = pts.last;
        final d = (n - last).distance;
        if (d < 0.003) return; // Filter out dense sampling points
        setState(() => _draftPoints = [...pts, n]);
      case _DrawTool.line:
      case _DrawTool.rect:
      case _DrawTool.ellipse:
      case _DrawTool.arrow:
        setState(() => _draftEnd = n);
      case _DrawTool.text:
        break;
    }
  }

  void _onDrawPanEnd(Offset? local) {
    if (_objDragActive) {
      _commitObjTransform();
      return;
    }
    switch (_drawTool) {
      case _DrawTool.pen:
      case _DrawTool.mosaic:
        final pts = _draftPoints;
        if (pts != null && pts.length >= 2) {
          final flat = <double>[];
          for (final p in pts) {
            flat.add(p.dx);
            flat.add(p.dy);
          }
          _commitDraw({
            'tool': _drawTool == _DrawTool.mosaic ? 'mosaic' : 'pen',
            'color': _drawColor,
            'width': _drawWidth,
            'points': flat,
          });
        }
        setState(() => _draftPoints = null);
      case _DrawTool.line:
      case _DrawTool.rect:
      case _DrawTool.ellipse:
      case _DrawTool.arrow:
        final s = _draftStart;
        final e = _draftEnd;
        if (s != null && e != null && (e - s).distance > 0.006) {
          if (_drawTool == _DrawTool.rect || _drawTool == _DrawTool.ellipse) {
            // Objectized shape: converted to x/y/w/h (normalized, keeping width and height correct)
            final r = Rect.fromPoints(s, e);
            _commitObject({
              'tool': _drawTool == _DrawTool.rect ? 'rect' : 'ellipse',
              'color': _drawColor,
              'width': _drawWidth,
              'x': r.left,
              'y': r.top,
              'w': r.width,
              'h': r.height,
              'angle': 0.0,
            });
          } else {
            _commitDraw({
              'tool': _drawTool == _DrawTool.line ? 'line' : 'arrow',
              'color': _drawColor,
              'width': _drawWidth,
              'points': <double>[s.dx, s.dy, e.dx, e.dy],
            });
          }
        }
        setState(() {
          _draftStart = null;
          _draftEnd = null;
        });
      case _DrawTool.text:
        break;
    }
  }

  /// Submit an objectified shape (rect/ellipse/text) and automatically select it for further
  /// adjustment. The object content is drawn directly by the canvas painter, without recalculating
  /// the server background.
  void _commitObject(Map<String, Object> obj) {
    _pushUndo();
    setState(() {
      obj['id'] = ++_objIdSeq;
      _params = _params.copyWith(drawStrokes: [..._params.drawStrokes, obj]);
      _selIndex = _params.drawStrokes.length - 1;
    });
  }

  /// Whether it is an "empty text area box with no input content" (no visual content, can be
  /// cleaned silently).
  bool _isEmptyTextObject(Map<String, Object> s) =>
      s['tool'] == 'text' && (s['text'] as String? ?? '').isEmpty;

  /// Remove all empty text area boxes: called when switching tools/leaving the drawing
  /// page/creating new text in the blank space.
  void _removeEmptyTextObjects() {
    if (!_params.drawStrokes.any(_isEmptyTextObject)) return;
    setState(() {
      _params = _params.copyWith(
        drawStrokes:
            _params.drawStrokes.where((s) => !_isEmptyTextObject(s)).toList(),
      );
      _selIndex = -1;
      _objDraftRect = null;
    });
  }

  /// When clicking the "Text" tool: Create an empty text area box in the center of the image and
  /// select it. The handle in the lower right corner of the area box can be zoomed/rotated, the
  /// close button in the upper left corner can be deleted, long press (or drag directly) to move
  /// the position; the empty text area box displays a "Please enter text" prompt (l10n). There is
  /// no pre-built area frame for rectangle/ellipse: hold down and drag to draw the shape, and then
  /// release the area frame to automatically select and display it.
  void _createCenterObject() {
    final obj = <String, Object>{
      'tool': 'text',
      'text': '',
      'color': _drawColor,
      'width': 0.06,
      'x': 0.37,
      'y': 0.47,
      'w': 0.26,
      'h': 0.06,
      'angle': 0.0,
      'bold': _textBold,
      'italic': _textItalic,
      'underline': _textUnderline,
    };
    _pushUndo();
    setState(() {
      obj['id'] = ++_objIdSeq;
      // By the way, clear the remaining empty text area boxes (clean + create merge into one undo record)
      final strokes = _params.drawStrokes
          .where((s) => !_isEmptyTextObject(s))
          .toList();
      _params = _params.copyWith(drawStrokes: [...strokes, obj]);
      _selIndex = strokes.length;
      _textEditTargetId = -1;
      // The slider is synchronized to the font size of the new text area (font size = slider/50)
      _drawWidthSlider = (0.06 * 50).clamp(1, 20).toDouble();
    });
  }

  /// Font style switch (bold/italic/underline): It takes effect in real time during input and is
  /// written to the object when submitted; when the text object is selected, the object is written
  /// immediately and textPng is re-rendered (save consistent).
  void _onTextStyleToggle(String key) {
    final next = key == 'bold'
        ? !_textBold
        : key == 'italic'
        ? !_textItalic
        : !_textUnderline;
    setState(() {
      if (key == 'bold') {
        _textBold = next;
      } else if (key == 'italic') {
        _textItalic = next;
      } else {
        _textUnderline = next;
      }
    });
    // In-place input: Styles are written to objects uniformly with submission, no need to update immediately
    if (_textEditing != null) return;
    final idx = _selIndex;
    if (idx < 0 || idx >= _params.drawStrokes.length) return;
    if (_params.drawStrokes[idx]['tool'] != 'text') return;
    _applyTextStyleTo(
      idx,
      _textBold,
      _textItalic,
      _textUnderline,
    );
  }

  /// Write the font style to the selected text object; re-render textPng when there is content and
  /// adjust w according to the new aspect ratio (the center and font size remain unchanged).
  /// Rendering is asynchronous and repositioned by id after completion to avoid writing the wrong
  /// object during list changes.
  Future<void> _applyTextStyleTo(
    int idx,
    bool bold,
    bool italic,
    bool underline,
  ) async {
    final s = _params.drawStrokes[idx];
    final id = (s['id'] as num?)?.toInt() ?? -1;
    final text = s['text'] as String? ?? '';
    final color = (s['color'] as num?)?.toInt() ?? _drawColor;
    Uint8List? png;
    double? aspect;
    if (text.isNotEmpty) {
      try {
        final r = await _renderTextPng(
          text,
          fontSize: 96,
          color: color,
          maxWidth: 1400,
          bold: bold,
          italic: italic,
          underline: underline,
        );
        png = r.bytes;
        aspect = r.aspect;
      } catch (_) {}
    }
    if (!mounted) return;
    final list = [..._params.drawStrokes];
    final curIdx = id < 0 ? idx : list.indexWhere((e) => (e['id'] as num?)?.toInt() == id);
    if (curIdx < 0) return;
    final cur = Map<String, Object>.from(list[curIdx]);
    cur['bold'] = bold;
    cur['italic'] = italic;
    cur['underline'] = underline;
    if (png != null && aspect != null) {
      cur['textPng'] = png;
      final rect = _objNormRect(cur);
      final h = rect.height;
      final w = (h * aspect).clamp(0.01, 2.0).toDouble();
      cur['h'] = h;
      cur['width'] = h;
      cur['w'] = w;
      cur['x'] = rect.center.dx - w / 2;
      cur['y'] = rect.center.dy - h / 2;
    }
    _pushUndo();
    list[curIdx] = cur;
    setState(() => _params = _params.copyWith(drawStrokes: list));
  }

  /// Click on the color palette below: if there is a selected object → change the object color;
  /// otherwise, change the current drawing color. The object is drawn by the canvas painter in real
  /// time, without recalculating the background; the text object needs to be re-rendered
  /// synchronously textPng (the server uses it to synthesize it when saving to ensure consistent
  /// colors).
  Future<void> _onPalettePick(int c) async {
    final idx = _selIndex;
    final strokes = _params.drawStrokes;
    if (idx >= 0 && idx < strokes.length && _isObjectStroke(strokes[idx])) {
      _pushUndo();
      final list = [...strokes];
      final s = Map<String, Object>.from(list[idx]);
      s['color'] = c;
      if (s['tool'] == 'text') {
        final text = s['text'] as String? ?? '';
        if (text.isNotEmpty) {
          try {
            final r = await _renderTextPng(
              text,
              fontSize: 96,
              color: c,
              maxWidth: 1400,
              bold: s['bold'] == true,
              italic: s['italic'] == true,
              underline: s['underline'] == true,
            );
            if (r.bytes != null) s['textPng'] = r.bytes!;
          } catch (_) {}
        }
      }
      list[idx] = s;
      if (!mounted) return;
      setState(() {
        _params = _params.copyWith(drawStrokes: list);
        _drawColor = c;
      });
    } else {
      setState(() => _drawColor = c);
    }
  }

  /// Drag the slider below: There is a selected object → change the object thickness (text = font
  /// size) in real time; otherwise, change the current drawing thickness. The text object in
  /// in-place input is the selected object, and it also takes effect in real time (the brush draws
  /// real-time text).
  void _onDrawWidthChanged(double v) {
    final idx = _selIndex;
    final strokes = _params.drawStrokes;
    if (idx >= 0 && idx < strokes.length && _isObjectStroke(strokes[idx])) {
      if (!_objWidthPending) {
        _pushUndo(); // Record the status before adjustment
        _objWidthPending = true;
      }
      final list = [...strokes];
      final s = Map<String, Object>.from(list[idx]);
      if (s['tool'] == 'text') {
        // Text font size: h = slider*20/1000 (0.02..0.4), w scales according to the original aspect ratio
        final newH = (v / 1000 * 20).clamp(0.02, 0.4).toDouble();
        final oldH = (s['h'] as num?)?.toDouble() ?? newH;
        final oldW = (s['w'] as num?)?.toDouble() ?? newH;
        final aspect = oldW / oldH;
        s['width'] = newH;
        s['h'] = newH;
        s['w'] = (newH * aspect).clamp(0.01, 2.0);
      } else {
        s['width'] = (v / 1000).toDouble();
      }
      list[idx] = s;
      setState(() {
        _params = _params.copyWith(drawStrokes: list);
        _drawWidthSlider = v;
      });
    } else {
      setState(() => _drawWidthSlider = v);
    }
  }

  /// Release the slider: When the object is being reselected, the text needs to be re-rendered as
  /// high-definition textPng (save consistent), and other objects are drawn by the painter in real
  /// time without recalculating the background.
  Future<void> _onDrawWidthChangedEnd() async {
    final idx = _selIndex;
    if (!_objWidthPending) return;
    _objWidthPending = false;
    if (idx < 0 || idx >= _params.drawStrokes.length) return;
    final s = _params.drawStrokes[idx];
    if (s['tool'] != 'text') return;
    final text = s['text'] as String? ?? '';
    final color = (s['color'] as num?)?.toInt() ?? _drawColor;
    if (text.isEmpty) return;
    try {
      final r = await _renderTextPng(
        text,
        fontSize: 96,
        color: color,
        maxWidth: 1400,
        bold: s['bold'] == true,
        italic: s['italic'] == true,
        underline: s['underline'] == true,
      );
      if (r.bytes == null) return;
      final list = [..._params.drawStrokes];
      final ns = Map<String, Object>.from(list[idx]);
      ns['textPng'] = r.bytes!;
      final h = (s['h'] as num?)?.toDouble() ?? 0.1;
      final w = (h * r.aspect).clamp(0.01, 2.0);
      ns['w'] = w;
      list[idx] = ns;
      if (!mounted) return;
      setState(() => _params = _params.copyWith(drawStrokes: list));
    } catch (_) {}
  }

  /// Click on the canvas: close the button to delete the object; click on the text area box and use
  /// the keyboard to input on the spot; click on other objects to only select them (the
  /// color/thickness/style can be adjusted in place using the lower panel); click on the blank
  /// space to only uncheck the input box - no input box will be played (a new text area box is
  /// created by the "Text" button).
  void _onDrawTapUp(Offset local) {
    final n = _toNorm(local);
    // Entering text in place:
    // - Click the Close button → discard the input and delete the object
    // - Click inside the input area → continue typing (re-pull the keyboard up when it is retracted)
    // - Click elsewhere → Submit input
    if (_textEditing != null) {
      if (_selIndex >= 0 && _hitClose(n)) {
        _cancelTextEdit(deleteTarget: true);
        return;
      }
      final editIdx = _params.drawStrokes.indexWhere(
        (s) => (s['id'] as num?)?.toInt() == _textEditTargetId,
      );
      if (editIdx >= 0 && _hitObject(n) == editIdx) {
        _textEditing!.focus.requestFocus(); // Put away the keyboard and click in the frame to refocus.
        return;
      }
      _commitTextEdit();
      return;
    }
    // Click the close button of the selected object → delete; click on the handle area → keep selected (to prevent accidental touch cancellation)
    if (_selIndex >= 0 && _hitClose(n)) {
      _deleteSelectedObject();
      return;
    }
    if (_selIndex >= 0 && _hitHandle(n)) {
      return;
    }
    // Click the object → select; empty text area box (or click the selected text again) → enter input
    final hit = _hitObject(n);
    if (hit >= 0) {
      final s = _params.drawStrokes[hit];
      final isText = s['tool'] == 'text';
      final emptyText = isText && (s['text'] as String? ?? '').isEmpty;
      if (isText &&
          _drawTool == _DrawTool.text &&
          (emptyText || hit == _selIndex)) {
        _startTextEdit((s['id'] as num?)?.toInt() ?? -1);
        return;
      }
      setState(() {
        _selIndex = hit;
        // Synchronize the color palette/slider/style switch below to the current value of the object to facilitate in-place modification.
        _drawColor = (s['color'] as num?)?.toInt() ?? _drawColor;
        final w = (s['width'] as num?)?.toDouble();
        if (w != null) {
          // The text size is based on the height of the current area box (the width field will lag after the handle is scaled)
          _drawWidthSlider = isText
              ? (_objNormRect(s).height * 50).clamp(1, 20).toDouble()
              : (w * 1000).clamp(1, 20).toDouble();
        }
        if (isText) {
          _textBold = s['bold'] == true;
          _textItalic = s['italic'] == true;
          _textUnderline = s['underline'] == true;
        }
      });
      return;
    }
    // Click on blank space: Uncheck only (text input can only be accessed by clicking on the text area box)
    setState(() {
      _selIndex = -1;
      _objDraftRect = null;
    });
  }

  /// Abandon in-place input: close the keyboard and reset the editing state; deleteTarget will also
  /// delete the object (close button semantics = remove the area box and content, and discard the
  /// input draft that does not enter the undo stack).
  void _cancelTextEdit({bool deleteTarget = false}) {
    final te = _textEditing;
    if (te != null) {
      te.ctrl.dispose();
      te.focus.dispose();
    }
    final targetId = _textEditTargetId;
    setState(() {
      _textEditing = null;
      _textEditTargetId = -1;
    });
    if (deleteTarget) {
      final idx = _params.drawStrokes.indexWhere(
        (s) => (s['id'] as num?)?.toInt() == targetId,
      );
      if (idx >= 0) _deleteObjectAt(idx);
    }
  }

  /// Click the text area box: open the input locally (without popping up the dialog box), and the
  /// keyboard will pop up for direct input. Inherit the object's position/font size/color/style;
  /// delete the object when clearing the text and submitting it. The input text is drawn in the
  /// area frame in real time by a brush (with the area frame zooming and rotating). The real input
  /// box is hidden in the corner and does not intercept gestures - handles/close/move can be
  /// operated during input.
  void _startTextEdit(int targetId) {
    if (_textEditing != null) return; // Already entering
    if (targetId < 0) return;
    final idx = _params.drawStrokes.indexWhere(
      (s) => (s['id'] as num?)?.toInt() == targetId,
    );
    if (idx < 0) return;
    final s = _params.drawStrokes[idx];
    if (s['tool'] != 'text') return;
    setState(() {
      _selIndex = idx;
      _textEditTargetId = targetId;
      _drawColor = (s['color'] as num?)?.toInt() ?? _drawColor;
      _drawWidthSlider =
          (_objNormRect(s).height * 50).clamp(1, 20).toDouble();
      _textBold = s['bold'] == true;
      _textItalic = s['italic'] == true;
      _textUnderline = s['underline'] == true;
      _textEditing = _TextEditDraft(
        ctrl: TextEditingController(text: s['text'] as String? ?? ''),
        focus: FocusNode(),
      );
    });
  }

  /// In-place input is completed: render text PNG and write back the target object (addressing by
  /// id to avoid list changes during asynchronous rendering); clear text submission → delete the
  /// object. Position/font size takes the current area frame of the object (handle scaling/long
  /// press movement/rotation is allowed during input).
  Future<void> _commitTextEdit() async {
    final te = _textEditing;
    if (te == null) return;
    final text = te.ctrl.text.trim();
    final targetId = _textEditTargetId;
    te.ctrl.dispose();
    te.focus.dispose();
    setState(() {
      _textEditing = null;
      _textEditTargetId = -1;
    });
    if (text.isEmpty) {
      final idx = _params.drawStrokes.indexWhere(
        (s) => (s['id'] as num?)?.toInt() == targetId,
      );
      if (idx >= 0) _deleteObjectAt(idx);
      return;
    }
    try {
      final r = await _renderTextPng(
        text,
        fontSize: 96,
        color: _drawColor,
        maxWidth: 1400,
        bold: _textBold,
        italic: _textItalic,
        underline: _textUnderline,
      );
      if (r.bytes == null) return;
      final idx = _params.drawStrokes.indexWhere(
        (s) => (s['id'] as num?)?.toInt() == targetId && s['tool'] == 'text',
      );
      if (idx < 0) return; // Object has been deleted
      // Update text object: preserve center and angle (may have been moved/rotated in input),
      // Font size = current height of area frame, width is adapted according to text aspect ratio, content/style is refreshed
      final old = _params.drawStrokes[idx];
      final oldRect = _objNormRect(old);
      final h = oldRect.height.clamp(0.02, 0.4).toDouble();
      final w = (h * r.aspect).clamp(0.01, 2.0).toDouble();
      _pushUndo();
      if (!mounted) return;
      final list = [..._params.drawStrokes];
      list[idx] = {
        ...old,
        'text': text,
        'textPng': r.bytes!,
        'color': _drawColor,
        'width': h,
        'w': w,
        'h': h,
        'x': oldRect.center.dx - w / 2,
        'y': oldRect.center.dy - h / 2,
        'bold': _textBold,
        'italic': _textItalic,
        'underline': _textUnderline,
      };
      setState(() {
        _params = _params.copyWith(drawStrokes: list);
        _selIndex = idx;
      });
    } catch (_) {}
  }

  /// During the local input process, the width of the object area frame is adjusted in real time
  /// according to the current text (maintaining the center and font size), so that the selection
  /// frame always fits the text, preventing the text from being truncated by the area frame or
  /// overflowing and displaying incompletely before saving.
  void _relayoutLiveTextBox() {
    if (_textEditing == null) return;
    final id = _textEditTargetId;
    if (id < 0) return;
    final idx = _params.drawStrokes.indexWhere(
      (s) => (s['id'] as num?)?.toInt() == id,
    );
    if (idx < 0) return;
    final s = _params.drawStrokes[idx];
    if (s['tool'] != 'text') return;
    final text = _textEditing!.ctrl.text;
    final rect = _objNormRect(s);
    final h = rect.height.clamp(0.02, 0.4);
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontSize: 100,
          fontWeight: _textBold ? FontWeight.w700 : FontWeight.w400,
          fontStyle: _textItalic ? FontStyle.italic : FontStyle.normal,
          decoration: _textUnderline ? TextDecoration.underline : TextDecoration.none,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final w = text.isEmpty
        ? h * 4.33
        : (tp.height > 0
            ? (h * (tp.width / tp.height)).clamp(0.01, 2.0)
            : h * 4.33);
    final list = [..._params.drawStrokes];
    final ns = Map<String, Object>.from(list[idx]);
    ns['h'] = h;
    ns['width'] = h;
    ns['w'] = w;
    ns['x'] = rect.center.dx - w / 2;
    ns['y'] = rect.center.dy - h / 2;
    list[idx] = ns;
    setState(() => _params = _params.copyWith(drawStrokes: list));
  }

  /// Incorporate a confirmed stroke into the parameters (recalculate the preview after pushing into
  /// the undo stack).
  void _commitDraw(Map<String, Object> stroke) {
    _pushUndo();
    setState(() {
      _params = _params.copyWith(drawStrokes: [..._params.drawStrokes, stroke]);
    });
    _recomputePreview();
  }

  /// Use Flutter to render text into a transparent background PNG (supports Chinese/emoji/any text
  /// and bold/italic/underline styles), and returns the text aspect ratio for object size
  /// calculation.
  Future<({Uint8List? bytes, double aspect})> _renderTextPng(
    String text, {
    required double fontSize,
    required int color,
    required double maxWidth,
    bool bold = false,
    bool italic = false,
    bool underline = false,
  }) async {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: Color(color),
          fontSize: fontSize,
          fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
          fontStyle: italic ? FontStyle.italic : FontStyle.normal,
          decoration: underline
              ? TextDecoration.underline
              : TextDecoration.none,
          decorationColor: Color(color),
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout(maxWidth: math.max(maxWidth, 100000));
    if (tp.width <= 0 || tp.height <= 0) return (bytes: null, aspect: 1.0);
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    tp.paint(canvas, Offset.zero);
    final picture = recorder.endRecording();
    final uiImage = await picture.toImage(tp.width.ceil(), tp.height.ceil());
    final byteData = await uiImage.toByteData(format: ui.ImageByteFormat.png);
    return (
      bytes: byteData?.buffer.asUint8List(),
      aspect: tp.width / tp.height,
    );
  }

  // ---- Zoom ----
  final TextEditingController _widthCtrl = TextEditingController();
  final TextEditingController _heightCtrl = TextEditingController();
  bool _lockRatio = true;

  void _initResizeFields() {
    _widthCtrl.text = (_params.targetWidth ?? _info?.width ?? 0).toString();
    _heightCtrl.text = (_params.targetHeight ?? _info?.height ?? 0).toString();
  }

  void _onWidthChanged(String v) {
    final w = int.tryParse(v);
    if (w == null || w <= 0 || _info == null) return;
    _pushUndo();
    if (_lockRatio) {
      final ratio = _info!.height / _info!.width;
      final h = (w * ratio).round();
      _heightCtrl.text = h.toString();
      _params = _params.copyWith(targetWidth: w, targetHeight: h);
    } else {
      _params = _params.copyWith(targetWidth: w);
    }
    _recomputePreview();
  }

  void _onHeightChanged(String v) {
    final h = int.tryParse(v);
    if (h == null || h <= 0 || _info == null) return;
    _pushUndo();
    if (_lockRatio) {
      final ratio = _info!.width / _info!.height;
      final w = (h * ratio).round();
      _widthCtrl.text = w.toString();
      _params = _params.copyWith(targetWidth: w, targetHeight: h);
    } else {
      _params = _params.copyWith(targetHeight: h);
    }
    _recomputePreview();
  }

  void _applyScale(double factor) {
    if (_info == null) return;
    _pushUndo();
    final w = (_info!.width * factor).round();
    final h = (_info!.height * factor).round();
    _widthCtrl.text = w.toString();
    _heightCtrl.text = h.toString();
    _params = _params.copyWith(targetWidth: w, targetHeight: h);
    _recomputePreview();
  }

  // ---- Rotate/Flip ----
  void _rotate(int delta) {
    _pushUndo();
    setState(() {
      var a = (_params.rotateAngle + delta) % 360;
      if (a < 0) a += 360;
      _params = _params.copyWith(rotateAngle: a);
    });
    _recomputePreview();
  }

  void _toggleFlipH() {
    _pushUndo();
    setState(() {
      _params = _params.copyWith(flipHorizontal: !_params.flipHorizontal);
      _schedulePreview();
    });
  }

  void _toggleFlipV() {
    _pushUndo();
    setState(() {
      _params = _params.copyWith(flipVertical: !_params.flipVertical);
      _schedulePreview();
    });
  }

  // ---- Filter ----
  final List<Map<String, String>> _filters = const [
    {'key': 'none', 'labelKey': 'editor_filter_original'},
    {'key': 'bw', 'labelKey': 'editor_filter_bw'},
    {'key': 'sepia', 'labelKey': 'editor_filter_sepia'},
    {'key': 'vintage', 'labelKey': 'editor_filter_vintage'},
    {'key': 'cool', 'labelKey': 'editor_filter_cool'},
    {'key': 'warm', 'labelKey': 'editor_filter_warm'},
  ];

  // ----Save ----
  Future<void> _save({required bool overwrite}) async {
    if (_bytes == null || _info == null) return;
    _commitCropIfNeeded();
    // When text is input in place: automatically submit and save it as an object first to avoid loss when saving.
    if (_textEditing != null) {
      await _commitTextEdit();
      if (!mounted) return;
    }
    // Discard empty text area boxes with no input content (no visual content, does not affect the undo stack)
    if (_params.drawStrokes.any(_isEmptyTextObject)) {
      _params = _params.copyWith(
        drawStrokes:
            _params.drawStrokes.where((s) => !_isEmptyTextObject(s)).toList(),
      );
    }
    final l10n = L10n.of(context);
    final navigator = Navigator.of(context);
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(
          children: [
            CircularProgressIndicator(),
            SizedBox(width: 16),
            Text('…'),
          ],
        ),
      ),
    );
    try {
      // Check if there is a file size limit
      final sizeLimitKB = int.tryParse(_fileSizeLimitCtrl.text) ?? 0;
      Uint8List out;
      if (_params.stripOnly && !_params.hasVisualChanges) {
        // Only clear metadata: byte-level lossless stripping (no re-encoding, no loss of image quality)
        out = ImageMetadataService.stripMetadataBytes(_bytes!, isPng: _isPng);
      } else if (sizeLimitKB > 0 && !_isPng) {
        // Use smart encoding: automatically adjust quality to meet size constraints
        out = await _service.encodeWithSizeLimit(
          _bytes!,
          _params,
          targetSizeKB: sizeLimitKB,
        );
      } else {
        out = await _service.edit(
          _bytes!,
          _params,
          quality: _quality,
          preview: false,
          isPng: _isPng,
        );
      }
      final dir = File(widget.imagePath).parent.path;
      final base = p.basenameWithoutExtension(widget.imagePath);
      final ext = _isPng ? 'png' : 'jpg';
      String outPath;
      if (overwrite) {
        outPath = widget.imagePath;
      } else {
        outPath = p.join(dir, '${base}_edited.$ext');
        int i = 1;
        while (File(outPath).existsSync()) {
          outPath = p.join(dir, '${base}_edited_$i.$ext');
          i++;
        }
      }
      await File(outPath).writeAsBytes(out);
      _saved = true; // Saved: Subsequent exit (including return key) will no longer pop up the confirmation box.
      if (!mounted) return;
      navigator.pop();
      final sizeStr = _humanSize(out.length);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '${l10n.editor_saved}  (${l10n.editor_output_size(sizeStr)})',
          ),
        ),
      );
      navigator.pop(true);
    } catch (e) {
      if (!mounted) return;
      navigator.pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.editor_save_failed(e.toString())),
          backgroundColor: Colors.redAccent,
        ),
      );
    }
  }

  String _humanSize(int bytes) {
    const suffixes = ['B', 'KB', 'MB', 'GB'];
    var s = bytes.toDouble();
    var i = 0;
    while (s >= 1024 && i < suffixes.length - 1) {
      s /= 1024;
      i++;
    }
    return '${s.toStringAsFixed(1)} ${suffixes[i]}';
  }

  /// Return key interception: A confirmation dialog box will pop up when there are unsaved
  /// modifications (including the uncommitted cropping box of the crop tab); if no modifications
  /// have been made or have been saved, the confirmation dialog box will pop up; no dialog will pop
  /// up.
  Future<void> _confirmExit() async {
    final l10n = L10n.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.editor_exit_confirm_title),
        content: Text(l10n.editor_exit_confirm_message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.ui_cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.editor_exit_discard),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        // No modifications have been made or saved: exit directly without dialog;
        // The confirmation box will pop up only if there are unsaved modifications to prevent accidental touch and loss of adjustments during editing.
        if (!_hasUnsavedEdits) {
          Navigator.of(context).pop();
          return;
        }
        _confirmExit();
      },
      child: Scaffold(
        // The drawing page turns off keyboard avoidance: the canvas size remains stable when entering text in place.
        // The auxiliary box/handle does not scale and jump when the keyboard pops up (the keyboard temporarily covers the lower panel).
        // Other pages (such as zoomed input boxes) retain the default avoidance behavior.
        resizeToAvoidBottomInset: !_drawTabActive,
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: theme.colorScheme.surface,
          foregroundColor: theme.colorScheme.onSurface,
          // Six buttons evenly cover the top bar: Exit / Reset / Cancel / OK / Undo / Three-dot menu
          automaticallyImplyLeading: false,
          titleSpacing: 0,
          title: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              // Exit: maybePop is intercepted by PopScope, and the confirmation box will still pop up if there are unsaved changes.
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.arrow_back),
                onPressed: () => Navigator.of(context).maybePop(),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.restart_alt),
                tooltip: l10n.editor_reset,
                onPressed: _resetTab,
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close),
                tooltip: l10n.ui_cancel,
                onPressed: _cancelTab,
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.check),
                tooltip: l10n.ui_confirm,
                onPressed: _confirmTab,
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Broken.undo),
                tooltip: l10n.editor_undo,
                onPressed: _undoStack.isEmpty ? null : _undoEdit,
              ),
              PopupMenuButton<bool>(
                icon: const Icon(Icons.save_outlined),
                tooltip: l10n.editor_save_as_copy,
                onSelected: (overwrite) => _save(overwrite: overwrite),
                itemBuilder: (_) => [
                  PopupMenuItem(
                    value: false,
                    child: Text(l10n.editor_save_as_copy),
                  ),
                  PopupMenuItem(
                    value: true,
                    child: Text(l10n.editor_overwrite_original),
                  ),
                ],
              ),
            ],
          ),
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _unsupported
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    l10n.editor_unsupported,
                    textAlign: TextAlign.center,
                  ),
                ),
              )
            : Column(
                children: [
                  Expanded(
                    child: LayoutBuilder(
                      builder: (ctx, constraints) {
                        _displayRect = _computeDisplayRect(constraints.biggest);
                        return Stack(
                          children: [
                            Center(
                              child: _previewBytes == null
                                  ? const SizedBox.shrink()
                                  : Image.memory(
                                      _previewBytes!,
                                      fit: BoxFit.contain,
                                      gaplessPlayback: true,
                                    ),
                            ),
                            if (_processing)
                              const Center(
                                child: CircularProgressIndicator(
                                  color: Colors.white70,
                                ),
                              ),
                            if (_cropTabActive && _cropRect != null)
                              Positioned.fill(
                                child: GestureDetector(
                                  onPanStart: (d) =>
                                      _onCropPanStart(d.localPosition),
                                  onPanUpdate: (d) =>
                                      _onCropPanUpdate(d.localPosition),
                                  onPanEnd: (_) => setState(() {
                                    _dragMode = _CropDragMode.none;
                                    // Manually drag the cropping frame to break away from the default ratio and return to "Free"
                                    _selectedAspect = null;
                                  }),
                                  child: CustomPaint(
                                    painter: _CropPainter(
                                      displayRect: _displayRect,
                                      crop: _cropRect!,
                                    ),
                                  ),
                                ),
                              ),
                            if (_drawTabActive)
                              Positioned.fill(
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  // down:onPanStart reports finger down point instead of arena
                                  // Winning point (finger has moved 18px+ when winning, small box
                                  // All hit detection will fail, and handle dragging will fail)
                                  dragStartBehavior: DragStartBehavior.down,
                                  onTapUp: (d) => _onDrawTapUp(d.localPosition),
                                  onPanStart: (d) =>
                                      _onDrawPanStart(d.localPosition),
                                  onPanUpdate: (d) =>
                                      _onDrawPanUpdate(d.localPosition),
                                  onPanEnd: (_) => _onDrawPanEnd(null),
                                  onPanCancel: () {
                                    if (_objDragActive) {
                                      setState(() {
                                        _objDragActive = false;
                                        _objDragIsHandle = false;
                                        _objDraftRect = null;
                                        _draftPoints = null;
                                        _draftStart = null;
                                        _draftEnd = null;
                                      });
                                    }
                                  },
                                  onLongPressStart: (d) {
                                    final n = _toNorm(d.localPosition);
                                    // Long press the handle: also enter zoom/rotation
                                    if (_hitHandle(n)) {
                                      setState(() {
                                        _objDragActive = true;
                                        _objDragIsHandle = true;
                                        _objDragStartNorm = n;
                                        _snapshotSel();
                                      });
                                      return;
                                    }
                                    final hit = _hitObject(n);
                                    if (hit >= 0) {
                                      setState(() {
                                        _selIndex = hit;
                                        _objDragActive = true;
                                        _objDragIsHandle = false;
                                        _objDragStartNorm = n;
                                        _snapshotSel();
                                      });
                                      return;
                                    }
                                    // Long press on a blank space and then drag: Draw a draft consistent with normal dragging
                                    // (pan will no longer call back when long pressing to win in Gesture Arena)
                                    _startShapeDraftAt(n);
                                  },
                                  onLongPressMoveUpdate: (d) {
                                    final n = _toNorm(d.localPosition);
                                    if (_objDragActive) {
                                      if (!_objDragIsHandle) {
                                        _updateObjMove(n);
                                      }
                                      return;
                                    }
                                    _updateShapeDraft(n);
                                  },
                                  // Long press to end and normal drag to end the same set of submission logic
                                  onLongPressEnd: (_) => _onDrawPanEnd(null),
                                  onLongPressCancel: () {
                                    setState(() {
                                      _objDragActive = false;
                                      _objDragIsHandle = false;
                                      _objDraftRect = null;
                                      _draftPoints = null;
                                      _draftStart = null;
                                      _draftEnd = null;
                                    });
                                  },
                                  child: CustomPaint(
                                    painter: _DrawPreviewPainter(
                                      displayRect: _displayRect,
                                      tool: _drawTool,
                                      color: _drawColor,
                                      width: _drawWidth,
                                      points: _draftPoints,
                                      draftStart: _draftStart,
                                      draftEnd: _draftEnd,
                                      strokes: _params.drawStrokes,
                                      selIndex: _selIndex,
                                      objDraftRect: _objDraftRect,
                                      objDraftAngle: _objDraftAngle,
                                      autoHideBoxes: _autoHideBoxes,
                                      textHint: l10n.editor_text_hint,
                                      textEditIdx: _textEditing != null
                                          ? _params.drawStrokes.indexWhere(
                                              (s) =>
                                                  (s['id'] as num?)?.toInt() ==
                                                  _textEditTargetId,
                                            )
                                          : -1,
                                      editText: _textEditing?.ctrl.text,
                                      editColor: _drawColor,
                                      editBold: _textBold,
                                      editItalic: _textItalic,
                                      editUnderline: _textUnderline,
                                    ),
                                  ),
                                ),
                              ),
                            // Hidden text input box: only accepts keyboard input (focus/IME),
                            // 1×1 and transparent without blocking gestures - real-time text is drawn from the top brush
                            // Draw within the area frame (scale/rotate with the area frame), handle/off/
                            // Mobile gestures will not be blocked by the input box during input
                            if (_drawTabActive && _textEditing != null)
                              Positioned(
                                left: 0,
                                top: 0,
                                width: 1,
                                height: 1,
                                child: IgnorePointer(
                                  child: Opacity(
                                    opacity: 0,
                                    child: SizedBox(
                                      width: 1,
                                      height: 1,
                                      child: TextField(
                                        controller: _textEditing!.ctrl,
                                        focusNode: _textEditing!.focus,
                                        autofocus: true,
                                        maxLines: 1,
                                        // Each input triggers a redraw: the brush puts the text in real time
                                        // Draw into area box
                                        onChanged: (_) => _relayoutLiveTextBox(),
                                        onSubmitted: (_) =>
                                            _commitTextEdit(),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                  ClipRRect(
                    borderRadius: const BorderRadius.only(
                      topLeft: Radius.circular(16),
                      topRight: Radius.circular(16),
                    ),
                    child: Container(
                      color: Theme.of(context).colorScheme.surface,
                      child: SafeArea(
                        top: false,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _buildTabBar(l10n),
                            // Fixed panel height (lower to make room for the picture preview area) +
                            // Vertically centered + scrollable: the content of each tab naturally has a large difference in height.
                            // The fixed height ensures that the size of the image preview area is stable when switching; when the content is small
                            // The vertical centering does not appear empty, and the content can be scrolled beyond the (zoom page/small screen).
                            SizedBox(
                              height: 220,
                              child: AnimatedSwitcher(
                                duration: const Duration(milliseconds: 150),
                                child: KeyedSubtree(
                                  key: ValueKey(_tab),
                                  child: LayoutBuilder(
                                    builder: (ctx, constraints) =>
                                        SingleChildScrollView(
                                          child: ConstrainedBox(
                                            constraints: BoxConstraints(
                                              minHeight: constraints.maxHeight,
                                            ),
                                            child: Container(
                                              alignment: Alignment.center,
                                              width: double.infinity,
                                              child: _buildPanel(l10n),
                                            ),
                                          ),
                                        ),
                                  ),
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
      ),
    );
  }

  /// Universal pill button: tab bar/filter/crop ratio/zoom ratio share the same vision.
  Widget _pill(
    String label, {
    required bool selected,
    required VoidCallback onTap,
    IconData? icon,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(24),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: ShapeDecoration(
            color: selected ? scheme.primary : Colors.transparent,
            shape: StadiumBorder(
              side: BorderSide(
                color: selected ? scheme.primary : scheme.outline.withAlpha(80),
              ),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(
                  icon,
                  size: 16,
                  color: selected ? scheme.onPrimary : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  color: selected ? scheme.onPrimary : scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTabBar(L10n l10n) {
    final tabs = [
      (_EditorTab.adjust, l10n.editor_adjust),
      (_EditorTab.draw, l10n.ui_draw),
      (_EditorTab.filters, l10n.editor_filters),
      (_EditorTab.resize, l10n.editor_resize),
      (_EditorTab.rotate, l10n.editor_rotate_flip),
      (_EditorTab.crop, l10n.editor_crop),
      (_EditorTab.strip, l10n.editor_strip_only),
    ];
    return SizedBox(
      height: 46,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        child: Row(
          children: tabs
              .map(
                (t) => _pill(
                  t.$2,
                  selected: _tab == t.$1,
                  onTap: () => _switchTab(t.$1),
                ),
              )
              .toList(),
        ),
      ),
    );
  }

  Widget _buildPanel(L10n l10n) {
    switch (_tab) {
      case _EditorTab.adjust:
        return _buildAdjustPanel(l10n);
      case _EditorTab.filters:
        return _buildFiltersPanel(l10n);
      case _EditorTab.resize:
        return _buildResizePanel(l10n);
      case _EditorTab.rotate:
        return _buildRotatePanel(l10n);
      case _EditorTab.crop:
        return _buildCropPanel(l10n);
      case _EditorTab.draw:
        return _buildDrawPanel(l10n);
      case _EditorTab.strip:
        return _buildStripPanel(l10n);
    }
  }

  Widget _sectionTitle(String title) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
    child: Text(
      title,
      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
    ),
  );

  Widget _buildAdjustPanel(L10n l10n) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      width: double.infinity,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _slider(
            l10n.editor_brightness,
            _params.brightness,
            0.2,
            2.0,
            Icons.wb_sunny_outlined,
            (v) {
              _params = _params.copyWith(brightness: v);
              _schedulePreview();
            },
          ),
          _slider(
            l10n.editor_contrast,
            _params.contrast,
            0.2,
            2.0,
            Icons.contrast,
            (v) {
              _params = _params.copyWith(contrast: v);
              _schedulePreview();
            },
          ),
          _slider(
            l10n.editor_saturation,
            _params.saturation,
            0.0,
            2.0,
            Icons.opacity,
            (v) {
              _params = _params.copyWith(saturation: v);
              _schedulePreview();
            },
          ),
        ],
      ),
    );
  }

  Widget _slider(
    String label,
    double value,
    double min,
    double max,
    IconData icon,
    ValueChanged<double> onChanged,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                icon,
                size: 16,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Text(label, style: const TextStyle(fontSize: 13)),
              const Spacer(),
              Text(
                value.toStringAsFixed(2),
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(context).colorScheme.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          SizedBox(
            height: 36,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
              ),
              child: Slider(
                value: value,
                min: min,
                max: max,
                // Push the undo stack when dragging: one drag = one step of undoing (not frame by frame)
                onChangeStart: (_) => _pushUndo(),
                onChanged: onChanged,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFiltersPanel(L10n l10n) {
    return SizedBox(
      height: 46,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(
          children: _filters.map((f) {
            final key = f['key']!;
            final label = _filterLabel(f['labelKey']!, l10n);
            final selected = _params.filter == key;
            return _pill(
              label,
              selected: selected,
              onTap: () {
                _pushUndo();
                setState(() => _params = _params.copyWith(filter: key));
                _schedulePreview();
              },
            );
          }).toList(),
        ),
      ),
    );
  }

  String _filterLabel(String key, L10n l10n) {
    switch (key) {
      case 'editor_filter_original':
        return l10n.editor_filter_original;
      case 'editor_filter_bw':
        return l10n.editor_filter_bw;
      case 'editor_filter_sepia':
        return l10n.editor_filter_sepia;
      case 'editor_filter_vintage':
        return l10n.editor_filter_vintage;
      case 'editor_filter_cool':
        return l10n.editor_filter_cool;
      case 'editor_filter_warm':
        return l10n.editor_filter_warm;
      default:
        return key;
    }
  }

  // --- DPI Mode related status ---
  final TextEditingController _widthMMCtrl = TextEditingController();
  final TextEditingController _heightMMCtrl = TextEditingController();
  final TextEditingController _dpiCtrl = TextEditingController(text: '200');
  final TextEditingController _fileSizeLimitCtrl = TextEditingController();
  bool _isPhysicalMode = false;

  Widget _buildResizePanel(L10n l10n) {
    if (_info == null) return const SizedBox.shrink();
    if (_widthCtrl.text.isEmpty || _heightCtrl.text.isEmpty)
      _initResizeFields();
    const scales = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
    final curScale = (_params.targetWidth != null && _info!.width > 0)
        ? _params.targetWidth! / _info!.width
        : 1.0;

    // Synchronize physical size input box
    if (_isPhysicalMode) {
      final dpi = int.tryParse(_dpiCtrl.text) ?? 200;
      if (_widthCtrl.text.isNotEmpty) {
        final px = int.tryParse(_widthCtrl.text) ?? 0;
        final mm = (px / dpi * 25.4).round();
        if (_widthMMCtrl.text.isEmpty ||
            (_widthMMCtrl.text != mm.toString() &&
                !_widthMMCtrl.selection.isValid)) {
          // Only sync if the physical width box is not edited by the user
        }
      }
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Mode switch: pixel / physical size
          Row(
            children: [
              Expanded(
                child: SegmentedButton<bool>(
                  segments: [
                    ButtonSegment(
                      value: false,
                      label: Text(l10n.editor_mode_pixel),
                    ),
                    ButtonSegment(
                      value: true,
                      label: Text(l10n.editor_mode_physical),
                    ),
                  ],
                  selected: {_isPhysicalMode},
                  onSelectionChanged: (v) =>
                      setState(() => _isPhysicalMode = v.first),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (_isPhysicalMode) ...[
            // Physical size input mode (DPI + cm/mm → automatically calculate pixels)
            _sectionTitle(l10n.editor_physical_title),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _widthMMCtrl,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: InputDecoration(
                      labelText: l10n.editor_width_mm,
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: _onPhysicalWidthChanged,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _heightMMCtrl,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: InputDecoration(
                      labelText: l10n.editor_height_mm,
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: _onPhysicalHeightChanged,
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 80,
                  child: TextField(
                    controller: _dpiCtrl,
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: l10n.editor_dpi,
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (_) => _syncPhysicalToPixels(),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            // Default template
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                _presetChip(l10n.editor_preset_id_photo, 35, 25, 200),
                _presetChip(l10n.editor_preset_passport, 35, 45, 200),
                _presetChip(l10n.editor_preset_us_visa_mm, 51, 51, 300),
              ],
            ),
            const SizedBox(height: 8),
            // Converted pixel preview
            if (_widthCtrl.text.isNotEmpty && _heightCtrl.text.isNotEmpty)
              Text(
                l10n.editor_pixel_auto(
                  int.tryParse(_widthCtrl.text) ?? 0,
                  int.tryParse(_heightCtrl.text) ?? 0,
                ),
                style: TextStyle(
                  color: Theme.of(context).colorScheme.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            const SizedBox(height: 12),
          ],
          // Pixel size input (shown in both modes)
          _sectionTitle(
            _isPhysicalMode
                ? l10n.editor_pixel_result
                : l10n.editor_exact_dimensions,
          ),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _widthCtrl,
                  keyboardType: TextInputType.number,
                  readOnly: _isPhysicalMode,
                  decoration: InputDecoration(
                    labelText: l10n.editor_width_px,
                    isDense: true,
                    border: const OutlineInputBorder(),
                    filled: _isPhysicalMode,
                    fillColor: _isPhysicalMode
                        ? Theme.of(
                            context,
                          ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.3)
                        : null,
                  ),
                  onChanged: _isPhysicalMode ? null : _onWidthChanged,
                ),
              ),
              if (!_isPhysicalMode)
                IconButton(
                  icon: Icon(_lockRatio ? Icons.link : Icons.link_off),
                  tooltip: l10n.editor_lock_ratio,
                  color: _lockRatio
                      ? Theme.of(context).colorScheme.primary
                      : Theme.of(context).colorScheme.onSurfaceVariant,
                  onPressed: () => setState(() => _lockRatio = !_lockRatio),
                )
              else
                const SizedBox(width: 48),
              Expanded(
                child: TextField(
                  controller: _heightCtrl,
                  keyboardType: TextInputType.number,
                  readOnly: _isPhysicalMode,
                  decoration: InputDecoration(
                    labelText: l10n.editor_height_px,
                    isDense: true,
                    border: const OutlineInputBorder(),
                    filled: _isPhysicalMode,
                    fillColor: _isPhysicalMode
                        ? Theme.of(
                            context,
                          ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.3)
                        : null,
                  ),
                  onChanged: _isPhysicalMode ? null : _onHeightChanged,
                ),
              ),
            ],
          ),
          if (!_isPhysicalMode) ...[
            const SizedBox(height: 8),
            SizedBox(
              height: 44,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Row(
                  children: scales
                      .map(
                        (f) => _pill(
                          '${(f * 100).round()}%',
                          selected: (curScale - f).abs() < 0.01,
                          onTap: () => _applyScale(f),
                        ),
                      )
                      .toList(),
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          // File size limit
          _sectionTitle(l10n.editor_file_size_limit_title),
          TextField(
            controller: _fileSizeLimitCtrl,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(
              labelText: l10n.editor_file_size_limit_label,
              isDense: true,
              border: const OutlineInputBorder(),
              suffixText: 'KB',
            ),
            onChanged: (_) => _schedulePreview(),
          ),
          const SizedBox(height: 8),
          _slider(
            l10n.editor_quality,
            _quality.toDouble(),
            1,
            100,
            Icons.high_quality_outlined,
            (v) {
              setState(() => _quality = v.round());
              _schedulePreview();
            },
          ),
        ],
      ),
    );
  }

  Widget _presetChip(String label, int mmW, int mmH, int dpi) {
    return ActionChip(
      label: Text(label, style: const TextStyle(fontSize: 11)),
      onPressed: () {
        _dpiCtrl.text = dpi.toString();
        _widthMMCtrl.text = mmW.toString();
        _heightMMCtrl.text = mmH.toString();
        _syncPhysicalToPixels();
      },
    );
  }

  void _onPhysicalWidthChanged(String v) => _syncPhysicalToPixels();
  void _onPhysicalHeightChanged(String v) => _syncPhysicalToPixels();

  void _syncPhysicalToPixels() {
    if (!_isPhysicalMode || _info == null) return;
    final dpi = int.tryParse(_dpiCtrl.text) ?? 200;
    final mmW = double.tryParse(_widthMMCtrl.text) ?? 0;
    final mmH = double.tryParse(_heightMMCtrl.text) ?? 0;
    if (mmW <= 0 || mmH <= 0) return;
    final pxW = ((mmW / 25.4) * dpi).round();
    final pxH = ((mmH / 25.4) * dpi).round();
    _widthCtrl.text = pxW.toString();
    _heightCtrl.text = pxH.toString();
    _pushUndo();
    _params = _params.copyWith(targetWidth: pxW, targetHeight: pxH);
    _schedulePreview();
  }

  Widget _buildRotatePanel(L10n l10n) {
    final scheme = Theme.of(context).colorScheme;
    Widget rotateBtn(
      IconData icon,
      String tooltip,
      VoidCallback onTap, {
      bool active = false,
    }) => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton.filledTonal(
          style: IconButton.styleFrom(
            backgroundColor: active ? scheme.primary : null,
            foregroundColor: active ? scheme.onPrimary : null,
          ),
          icon: Icon(icon),
          tooltip: tooltip,
          onPressed: onTap,
        ),
      ],
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          rotateBtn(Icons.rotate_left, '90°', () => _rotate(-90)),
          rotateBtn(Icons.rotate_right, '90°', () => _rotate(90)),
          rotateBtn(
            Icons.flip,
            l10n.editor_flip,
            _toggleFlipH,
            active: _params.flipHorizontal,
          ),
          rotateBtn(
            Icons.flip_camera_android,
            l10n.editor_flip,
            _toggleFlipV,
            active: _params.flipVertical,
          ),
        ],
      ),
    );
  }

  Widget _buildCropPanel(L10n l10n) {
    // Proportional Pills (Reset/Cancel/Confirm have been moved to the top bar and take effect on all tabs)
    final aspects = <(String, double?)>[
      (l10n.editor_aspect_free, null),
      (l10n.editor_aspect_square, 1.0),
      (l10n.editor_aspect_4_3, 4 / 3),
      (l10n.editor_aspect_3_4, 3 / 4),
      (l10n.editor_passport_413_531, 413 / 531),
    ];
    return SizedBox(
      height: 46,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        child: Row(
          children: aspects
              .map(
                (a) => _pill(
                  a.$1,
                  selected: _selectedAspect == a.$2,
                  onTap: () => _setAspect(a.$2),
                ),
              )
              .toList(),
        ),
      ),
    );
  }

  Widget _buildStripPanel(L10n l10n) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            secondary: Icon(
              Icons.cleaning_services_outlined,
              color: scheme.primary,
              size: 22,
            ),
            title: Text(
              l10n.editor_strip_metadata,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
            ),
            value: _params.stripOnly,
            onChanged: (v) {
              _pushUndo();
              setState(() => _params = _params.copyWith(stripOnly: v));
            },
          ),
        ],
      ),
    );
  }

  Widget _buildDrawPanel(L10n l10n) {
    final scheme = Theme.of(context).colorScheme;
    // Display font style switch (bold/italic/underline) when text tool or text object is selected.
    final selIsText =
        _selIndex >= 0 &&
        _selIndex < _params.drawStrokes.length &&
        _params.drawStrokes[_selIndex]['tool'] == 'text';
    final showTextStyleRow =
        _drawTool == _DrawTool.text ||
        (selIsText && _params.drawStrokes[_selIndex]['tool'] == 'text');
    // The fixed height fills the panel, and the tool rows/swatches/sliders are evenly distributed using spaceEvenly.
    // No more large spaces at the bottom of panels due to lack of content.
    return SizedBox(
      height: 218,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          // Tool selection (7 types, horizontally scrollable)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _drawToolPill(l10n.ui_pen, _DrawTool.pen, Icons.edit_outlined),
                const SizedBox(width: 12),
                _drawToolPill(l10n.ui_text, _DrawTool.text, Icons.text_fields),
                const SizedBox(width: 12),
                _drawToolPill(l10n.ui_rect, _DrawTool.rect, Icons.crop_square),
                const SizedBox(width: 12),
                _drawToolPill(
                  l10n.ui_ellipse,
                  _DrawTool.ellipse,
                  Icons.circle_outlined,
                ),
                const SizedBox(width: 12),
                _drawToolPill(
                  l10n.ui_line,
                  _DrawTool.line,
                  Icons.horizontal_rule,
                ),
                const SizedBox(width: 12),
                _drawToolPill(
                  l10n.ui_arrow,
                  _DrawTool.arrow,
                  Icons.arrow_outward,
                ),
                const SizedBox(width: 12),
                _drawToolPill(l10n.ui_mosaic, _DrawTool.mosaic, Icons.blur_on),
              ],
            ),
          ),
          // Color swatches (colors are not available for Mosaic and are still reserved for use by other tools)
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (final c in _paletteColors)
                GestureDetector(
                  onTap: () => _onPalettePick(c),
                  child: Container(
                    margin: const EdgeInsets.symmetric(horizontal: 6),
                    width: 30,
                    height: 30,
                    decoration: BoxDecoration(
                      color: Color(c),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: _drawColor == c
                            ? scheme.primary
                            : scheme.outline.withAlpha(120),
                        width: _drawColor == c ? 3 : 1,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          // Font style: Bold/Italic/Underline (displayed when text tool or text object is selected)
          if (showTextStyleRow)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _textStyleToggle(l10n.editor_font_bold, _textBold, 'bold'),
                const SizedBox(width: 14),
                _textStyleToggle(l10n.editor_font_italic, _textItalic, 'italic'),
                const SizedBox(width: 14),
                _textStyleToggle(
                  l10n.editor_font_underline,
                  _textUnderline,
                  'underline',
                ),
              ],
            ),
          // Line width/text font size/mosaic grid size (the title switches with the tool: font/line thickness)
          Row(
            children: [
              const SizedBox(width: 20),
              Text(
                _drawTool == _DrawTool.text
                    ? l10n.ui_font_size
                    : l10n.ui_line_width,
                style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(width: 8),
              Icon(Icons.remove, size: 20, color: scheme.onSurfaceVariant),
              Expanded(
                child: Slider(
                  value: _drawWidthSlider,
                  min: 1,
                  max: 20,
                  onChanged: _onDrawWidthChanged,
                  onChangeEnd: (_) => _onDrawWidthChangedEnd(),
                ),
              ),
              Icon(Icons.add, size: 20, color: scheme.onSurfaceVariant),
              const SizedBox(width: 20),
            ],
          ),
        ],
      ),
    );
  }

  /// Text style switch pills: B=bold / I=italic / U=underline.
  Widget _textStyleToggle(String tooltip, bool active, String key) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: () => _onTextStyleToggle(key),
        borderRadius: BorderRadius.circular(18),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          decoration: BoxDecoration(
            color: active ? scheme.primary : scheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Text(
            key == 'bold' ? 'B' : key == 'italic' ? 'I' : 'U',
            style: TextStyle(
              fontSize: 15,
              fontWeight: key == 'bold' ? FontWeight.w800 : FontWeight.w500,
              fontStyle:
                  key == 'italic' ? FontStyle.italic : FontStyle.normal,
              decoration:
                  key == 'underline'
                      ? TextDecoration.underline
                      : TextDecoration.none,
              color: active ? scheme.onPrimary : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }

  /// Drawing Tools Pill (Brush/Text/Rectangle/Ellipse...).
  Widget _drawToolPill(String label, _DrawTool tool, IconData icon) {
    final scheme = Theme.of(context).colorScheme;
    final selected = _drawTool == tool;
    return InkWell(
      onTap: () {
        // Switch to other tools during in-place input: automatically save as an object first (submit internally when empty text
        // The object will be deleted automatically, and empty area box cleaning will no longer be done here to avoid competition with asynchronous submission and deletion errors)
        if (_textEditing != null) {
          if (tool != _DrawTool.text) _commitTextEdit();
        } else if (tool != _DrawTool.text) {
          _removeEmptyTextObjects();
        }
        setState(() {
          _drawTool = tool;
          if (tool != _DrawTool.text) {
            _disposeTextEdit();
          }
        });
        if (tool == _DrawTool.text) {
          // Text: Create an interactive area box in the center of the picture and select it (when inputting or when there is an empty area box
          // No repeated creation); rectangle/ellipse is not pre-built - press and drag to draw the shape, release the area frame
          if (_textEditing == null &&
              !_params.drawStrokes.any(_isEmptyTextObject)) {
            _createCenterObject();
          }
        }
      },
      borderRadius: BorderRadius.circular(20),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        decoration: BoxDecoration(
          color: selected ? scheme.primary : scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 18,
              color: selected ? scheme.onPrimary : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                color: selected ? scheme.onPrimary : scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _confirmCrop() {
    // Complete cropping: write the current cropping frame into parameters and exit the cropping page
    _switchTab(_EditorTab.adjust);
  }

  @override
  void dispose() {
    _widthCtrl.dispose();
    _heightCtrl.dispose();
    _disposeTextEdit();
    super.dispose();
  }
}

/// Edit State Snapshot (Undo Stack/Undo Restore Sharing): Parameters + Quality.
class _EditSnapshot {
  final ImageEditParams params;
  final int quality;
  const _EditSnapshot(this.params, this.quality);
}

/// Text in-place editing draft: Hide the input box's controller and focus. The position/font size
/// is taken from the current area frame of the target object, and the real-time text is drawn in
/// the frame by a brush.
class _TextEditDraft {
  final TextEditingController ctrl;
  final FocusNode focus;
  _TextEditDraft({required this.ctrl, required this.focus});
}

class _CropPainter extends CustomPainter {
  final Rect displayRect;
  final Rect crop; // Normalized 0..1

  _CropPainter({required this.displayRect, required this.crop});

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromLTWH(
      displayRect.left + crop.left * displayRect.width,
      displayRect.top + crop.top * displayRect.height,
      crop.width * displayRect.width,
      crop.height * displayRect.height,
    );
    // Draw an external darkening mask on the transparent layer, and then use clear to dig out the transparent cropping area on the mask.
    final fullRect = Rect.fromLTWH(0, 0, size.width, size.height);
    canvas.saveLayer(fullRect, Paint());
    final paint = Paint()..color = Colors.black.withValues(alpha: 0.55);
    canvas.drawRect(fullRect, paint);
    final clear = Paint()..blendMode = BlendMode.clear;
    canvas.drawRect(rect, clear);
    canvas.restore();

    // frame
    final border = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    canvas.drawRect(rect, border);

    // three point line
    final line = Paint()
      ..color = Colors.white.withValues(alpha: 0.4)
      ..strokeWidth = 1;
    for (var i = 1; i <= 2; i++) {
      final x1 = rect.left + rect.width * i / 3;
      final y1 = rect.top + rect.height * i / 3;
      canvas.drawLine(Offset(x1, rect.top), Offset(x1, rect.bottom), line);
      canvas.drawLine(Offset(rect.left, y1), Offset(rect.right, y1), line);
    }

    // corner handle
    final handle = Paint()..color = Colors.white;
    const hs = 10.0;
    for (final c in [
      rect.topLeft,
      rect.topRight,
      rect.bottomLeft,
      rect.bottomRight,
    ]) {
      canvas.drawRect(
        Rect.fromCenter(center: c, width: hs, height: hs),
        handle,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _CropPainter old) =>
      old.crop != crop || old.displayRect != displayRect;
}

/// Drawing preview brush: Superimpose the "in-progress" stroke on the preview image in real time
/// (it will be merged into _previewBytes by ImageEditService after you let go. This brush is only
/// responsible for draft display).
class _DrawPreviewPainter extends CustomPainter {
  final Rect displayRect;
  final _DrawTool tool;
  final int color;
  final double width; // Normalized line width
  final List<Offset>? points; // pen/mosaic Polyline (normalized)
  final Offset? draftStart; // line/rect/ellipse/arrow starting point (normalized)
  final Offset? draftEnd; // line/rect/ellipse/arrow end point (normalized)
  final List<Map<String, Object>> strokes; // Objectized Shape (rect/ellipse/text)
  final int selIndex; // Select object subscript
  final Rect? objDraftRect; // Real-time rectangle during dragging (normalized)
  final double objDraftAngle; // Real-time angle during dragging (degrees)
  final bool autoHideBoxes; // Automatically hide auxiliary boxes for unselected objects
  final String? textHint; // Input prompts in empty text area boxes (l10n)
  final int textEditIdx; // The subscript of the object being edited in place (live text is drawn with a brush)
  final String? editText; // Live text in in-place input (null = not typing)
  final int editColor; // Input Chinese text color (the panel can be switched in real time)
  final bool editBold; // Input style: bold
  final bool editItalic; // Input style: italic
  final bool editUnderline; // Input style: underline

  _DrawPreviewPainter({
    required this.displayRect,
    required this.tool,
    required this.color,
    required this.width,
    this.points,
    this.draftStart,
    this.draftEnd,
    this.strokes = const [],
    this.selIndex = -1,
    this.objDraftRect,
    this.objDraftAngle = 0,
    this.autoHideBoxes = true,
    this.textHint,
    this.textEditIdx = -1,
    this.editText,
    this.editColor = 0xFF000000,
    this.editBold = false,
    this.editItalic = false,
    this.editUnderline = false,
  });

  Offset _toPx(Offset norm, Rect r) =>
      Offset(r.left + norm.dx * r.width, r.top + norm.dy * r.height);

  @override
  void paint(Canvas canvas, Size size) {
    final r = displayRect;
    if (r.isEmpty || r.width <= 0 || r.height <= 0) return;
    // Drafts in progress only affect the draft itself; regardless of whether there is a draft, the content of the submitted object is the same as that of the submitted object.
    // All selection boxes must be drawn (otherwise everything will "disappear" after you let go and clear the draft, leaving only more and more.
    // invisible object)
    _paintDraft(canvas, r);
    _paintObjectsContent(canvas);
    _paintObjectBoxes(canvas);
  }

  // ---- Draft in progress (pen polyline/start and end point of shape/mosaic smear point) ----
  void _paintDraft(Canvas canvas, Rect r) {
    final strokeW = (width * r.width).clamp(1.0, 200.0);
    if (tool == _DrawTool.mosaic) {
      // Mosaic: translucent dots mark the smear range (formally rendered in isolate to make blocky blur)
      final pts = points;
      if (pts == null || pts.isEmpty) return;
      final paint = Paint()
        ..color = Color(color).withAlpha(70)
        ..style = PaintingStyle.fill;
      for (final p in pts) {
        final px = _toPx(p, r);
        canvas.drawCircle(px, strokeW / 2, paint);
      }
      return;
    }
    if (tool == _DrawTool.pen) {
      final pts = points;
      if (pts == null || pts.isEmpty) return;
      final paint = Paint()
        ..color = Color(color)
        ..strokeWidth = strokeW
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;
      final path = Path();
      for (var i = 0; i < pts.length; i++) {
        final p = _toPx(pts[i], r);
        if (i == 0) {
          path.moveTo(p.dx, p.dy);
        } else {
          path.lineTo(p.dx, p.dy);
        }
      }
      canvas.drawPath(path, paint);
      return;
    }
    if (tool == _DrawTool.line ||
        tool == _DrawTool.rect ||
        tool == _DrawTool.ellipse ||
        tool == _DrawTool.arrow) {
      final s = draftStart;
      final e = draftEnd;
      if (s == null || e == null) return; // No Draft: Just skip the draft itself
      final sp = _toPx(s, r);
      final ep = _toPx(e, r);
      final paint = Paint()
        ..color = Color(color)
        ..strokeWidth = strokeW
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;
      if (tool == _DrawTool.line) {
        canvas.drawLine(sp, ep, paint);
      } else if (tool == _DrawTool.rect) {
        canvas.drawRect(Rect.fromPoints(sp, ep), paint);
      } else if (tool == _DrawTool.ellipse) {
        canvas.drawOval(Rect.fromPoints(sp, ep), paint);
      } else {
        canvas.drawLine(sp, ep, paint);
        _drawArrowHead(canvas, sp, ep, paint);
      }
    }
    // text: There is no draft in progress (click the area box to input it on the spot, and it will be solidified after submission)
  }

  // ---- Object content drawing (real-time, consistent vision with server-side saved rendering) ----
  void _paintObjectsContent(Canvas canvas) {
    final d = displayRect;
    if (strokes.isEmpty) return;
    for (var i = 0; i < strokes.length; i++) {
      final s = strokes[i];
      final t = s['tool'] as String?;
      if (t != 'rect' && t != 'ellipse' && t != 'text') continue;
      final Rect nr;
      final double ang;
      if (i == selIndex && objDraftRect != null) {
        nr = objDraftRect!;
        ang = objDraftAngle;
      } else {
        nr = _objRectOf(s);
        ang = _objAngleOf(s);
      }
      final px = Rect.fromLTWH(
        d.left + nr.left * d.width,
        d.top + nr.top * d.height,
        nr.width * d.width,
        nr.height * d.height,
      );
      if (px.width <= 0 || px.height <= 0) continue;
      final colorValue = (s['color'] as num?)?.toInt() ?? 0xFF000000;
      final wn = (s['width'] as num?)?.toDouble() ?? 0.005;
      final strokeW = (wn * d.width).clamp(1.0, 200.0);
      final paint = Paint()
        ..color = Color(colorValue)
        ..strokeWidth = strokeW
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;
      canvas.save();
      canvas.translate(px.center.dx, px.center.dy);
      canvas.rotate(ang * math.pi / 180);
      final rect = Rect.fromCenter(
        center: Offset.zero,
        width: px.width,
        height: px.height,
      );
      if (t == 'rect') {
        canvas.drawRect(rect, paint);
      } else if (t == 'ellipse') {
        canvas.drawOval(rect, paint);
      } else {
        // Objects in in-place input: draw live text with the current style (rotate as the box scales)
        final editing = i == textEditIdx;
        final text = editing
            ? (editText ?? '')
            : (s['text'] as String? ?? '');
        final cValue = editing ? editColor : colorValue;
        final bold = editing ? editBold : s['bold'] == true;
        final italic = editing ? editItalic : s['italic'] == true;
        final underline = editing
            ? editUnderline
            : s['underline'] == true;
        if (text.isEmpty) {
          // Empty text area box: the input prompt (l10n) is displayed in the center and scales with the area box
          _paintTextHint(canvas, rect, textHint);
        } else {
          final fontSize = rect.height.clamp(4.0, 2000.0);
          final tp = TextPainter(
            text: TextSpan(
              text: text,
              style: TextStyle(
                color: Color(cValue),
                fontSize: fontSize,
                fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
                fontStyle: italic ? FontStyle.italic : FontStyle.normal,
                decoration: underline
                    ? TextDecoration.underline
                    : TextDecoration.none,
                decorationColor: Color(cValue),
              ),
            ),
            textDirection: TextDirection.ltr,
            maxLines: 1,
          )..layout(maxWidth: 100000);
          // The height is accurately scaled to the area frame height (consistent with the server-side saved rendering),
          // Center the text in the center of the area frame according to the actual width and height of the text
          final scale = tp.height > 0 ? rect.height / tp.height : 1.0;
          canvas.save();
          canvas.scale(scale, scale);
          tp.paint(canvas, Offset(-tp.width / 2, -tp.height / 2));
          canvas.restore();
        }
      }
      canvas.restore();
    }
  }

  // ---- Prompt in the empty text area box (l10n) ----
  void _paintTextHint(Canvas canvas, Rect rect, String? hint) {
    if (hint == null || hint.isEmpty) return;
    final tp = TextPainter(
      text: TextSpan(
        text: hint,
        style: TextStyle(
          color: const Color(0xFF1976D2),
          fontSize: rect.height.clamp(10.0, 64.0) * 0.55,
          fontWeight: FontWeight.w400,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: rect.width);
    tp.paint(
      canvas,
      Offset(rect.center.dx - tp.width / 2, rect.center.dy - tp.height / 2),
    );
  }

  // ---- Object selection box ----
  double _objAngleOf(Map<String, Object> s) =>
      (s['angle'] as num?)?.toDouble() ?? 0;

  Rect _objRectOf(Map<String, Object> s) {
    final x = (s['x'] as num).toDouble();
    final y = (s['y'] as num).toDouble();
    final w = (s['w'] as num).toDouble();
    final h = (s['h'] as num).toDouble();
    return Rect.fromLTWH(x, y, w, h);
  }

  List<Offset> _rotCorners(Rect pxRect, double angle) {
    final c = pxRect.center;
    final a = angle * math.pi / 180;
    final ca = math.cos(a);
    final sa = math.sin(a);
    final corners = [
      pxRect.topLeft,
      pxRect.topRight,
      pxRect.bottomRight,
      pxRect.bottomLeft,
    ];
    return corners.map((p) {
      final dx = p.dx - c.dx;
      final dy = p.dy - c.dy;
      return Offset(c.dx + dx * ca - dy * sa, c.dy + dx * sa + dy * ca);
    }).toList();
  }

  void _paintObjectBoxes(Canvas canvas) {
    final d = displayRect;
    if (strokes.isEmpty) return;
    final selColor = const Color(0xFF1976D2);
    // Unselected objects also use clearly visible medium gray strokes + corner points to avoid "no bounding box" for rectangles/ellipses.
    final idleColor = const Color(0xCC4A4A4A);
    final idleDot = Paint()
      ..color = const Color(0xCC4A4A4A)
      ..style = PaintingStyle.fill;
    for (var i = 0; i < strokes.length; i++) {
      final s = strokes[i];
      final t = s['tool'] as String?;
      if (t != 'rect' && t != 'ellipse' && t != 'text') continue;
      Rect nr;
      double ang;
      if (i == selIndex && objDraftRect != null) {
        nr = objDraftRect!;
        ang = objDraftAngle;
      } else {
        nr = _objRectOf(s);
        ang = _objAngleOf(s);
      }
      final px = Rect.fromLTWH(
        d.left + nr.left * d.width,
        d.top + nr.top * d.height,
        nr.width * d.width,
        nr.height * d.height,
      );
      final corners = _rotCorners(px, ang);
      final selected = i == selIndex;
      // Automatically hide the auxiliary box: only select the object display area box/handle/close; other objects are only displayed
      // The graphics/text itself (without drawing any auxiliary lines) prevents the auxiliary boxes from interfering with the line of sight during editing.
      if (autoHideBoxes && !selected) continue;
      final border = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = selected ? 2 : 1.5
        ..color = selected ? selColor : idleColor;
      final path = Path()..moveTo(corners[0].dx, corners[0].dy);
      for (var k = 1; k < 4; k++) {
        path.lineTo(corners[k].dx, corners[k].dy);
      }
      path.close();
      canvas.drawPath(path, border);
      // If it is not selected, draw small dots in the 4 corners to ensure that the area frame is complete and legible.
      if (!selected) {
        for (final c in corners) {
          canvas.drawCircle(c, 3, idleDot);
        }
        continue;
      }
      // corner point
      final dot = Paint()..color = selColor;
      for (final c in corners) {
        canvas.drawCircle(c, 3, dot);
      }
      // Bottom right handle: Scale + Rotate
      final handle = corners[2];
      canvas.drawCircle(handle, 15, Paint()..color = selColor);
      canvas.drawCircle(handle, 8, Paint()..color = Colors.white);
      canvas.drawLine(
        handle + const Offset(-4, 4),
        handle + const Offset(4, -4),
        Paint()
          ..color = selColor
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.round,
      );
      // Close button in upper left corner
      final close = corners[0];
      canvas.drawCircle(close, 12, Paint()..color = const Color(0xFFD32F2F));
      final xp = Paint()
        ..color = Colors.white
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
        close + const Offset(-4, -4),
        close + const Offset(4, 4),
        xp,
      );
      canvas.drawLine(
        close + const Offset(4, -4),
        close + const Offset(-4, 4),
        xp,
      );
    }
  }

  void _drawArrowHead(Canvas canvas, Offset s, Offset e, Paint paint) {
    final dir = e - s;
    final len = dir.distance;
    if (len < 2) return;
    final u = Offset(dir.dx / len, dir.dy / len);
    final n = Offset(-u.dy, u.dx);
    final headLen = (paint.strokeWidth * 3).clamp(14.0, 80.0);
    const spread = 0.42;
    final base = Offset(e.dx - u.dx * headLen, e.dy - u.dy * headLen);
    final p1 = Offset(
      base.dx + n.dx * headLen * spread,
      base.dy + n.dy * headLen * spread,
    );
    final p2 = Offset(
      base.dx - n.dx * headLen * spread,
      base.dy - n.dy * headLen * spread,
    );
    final hp = Paint()
      ..color = paint.color
      ..strokeWidth = paint.strokeWidth * 0.8
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    canvas.drawLine(e, p1, hp);
    canvas.drawLine(e, p2, hp);
  }

  @override
  bool shouldRepaint(covariant _DrawPreviewPainter old) =>
      old.tool != tool ||
      old.color != color ||
      old.width != width ||
      old.displayRect != displayRect ||
      old.points != points ||
      old.draftStart != draftStart ||
      old.draftEnd != draftEnd ||
      old.strokes != strokes ||
      old.selIndex != selIndex ||
      old.objDraftRect != objDraftRect ||
      old.objDraftAngle != objDraftAngle ||
      old.textHint != textHint ||
      old.textEditIdx != textEditIdx ||
      old.editText != editText ||
      old.editColor != editColor ||
      old.editBold != editBold ||
      old.editItalic != editItalic ||
      old.editUnderline != editUnderline;
}
