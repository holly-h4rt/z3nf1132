import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../services/lyric_animation_style.dart';
import '../../../services/lyric_parser.dart';
import '../../../services/lyric_timeline.dart';
import '../../../services/preferences_service.dart';
import 'lyric_color_picker_dialog.dart';

/// Leave horizontal space on both sides of the lyrics view.
const double _kHPadding = 24.0;

/// PV four-ray flash point life (seconds).
const double _kPvSparkleLife = 0.26;

/// Leave blank space at the top and bottom of the single-line lyrics canvas: Leave margin for the
/// current word that is enlarged during playback to avoid being cropped by CustomPaint.
const double _kSingleLineCanvasPad = 8.0;

/// The height of the single-line lyrics special effects layer traversing upward: PV singing flash
/// point / ECHO When the hollow word fragments fly out from the slot, they can be displayed across
/// the cover card above (Stack clipBehavior: Clip.none + negative top Positioned breaks through the
/// 44dp slot boundary; the default cropping of the outer layer AnimatedSwitcher / SizeTransition
/// has been released together with the play page _buildSingleLineLyrics).
const double _kSingleLineFxCross = 160.0;

/// Meteor Fall: The time it takes for a word to float from the grid to the bottom of the screen
/// (**song seconds**, not wall clock seconds).
///
/// It’s much longer than the old version that “burns when it falls within the line” – it has to
/// float all the way to the bottom of the screen before landing. If it’s too fast, it will still
/// look like “falling one frame” instead of “floating away”.
///
/// ⚠️ The time base deliberately uses the song time instead of the wall clock: the falling progress
/// = `(current progress - the time when the word is finished) / duration`, so the progress does not move when paused ⇒ The entire falling words
/// stand still (consistent with other animations in this project), and there will be no position
/// jump in playback/pause/resume.
const int _kMeteorFallMs = 2300;

/// Meteor Falling: How many falling characters can be kept in the bottom stack area at most.
///
/// The settled words are baked into a [ui.Picture], and each frame is only played back once, so the
/// real overhead is not in drawing but in "re-recording at the moment of settling". This upper
/// limit is only used to prevent a long song from accumulating hundreds of falling characters (the
/// bottom of the screen has long been blurred, and no amount of more will have any visual benefit).
const int _kMeteorStackCap = 88;

/// Meteor Fall: The number of columns at the bottom of the stack (arrange the falling points to
/// make it look like a "pile" instead of a "one").
const int _kMeteorPileCols = 16;

/// Meteor Fall: How many layers can each column stack at most (for rotation, see
/// [_LyricsViewWidgetState]).
const int _kMeteorPileLevels = 3;

/// Falling meteor: scale and transparency after settling (darker and smaller than in flight, read
/// "pile at the bottom").
const double _kMeteorLandedScale = 0.82;
const double _kMeteorLandedAlpha = 0.55;

/// Meteor Fall: If the viewport is shorter than this height, "floating to the bottom of the screen
/// + stacking" will not be performed.
///
/// The single-row slot is only 44dp, and there is no depth to speak of. Falling will be directly
/// stuck on the cover; at this time, it will return to the old version of "burning out if it falls
/// within a row" (see [_MotionLinePainter._paintMeteor]).
const double _kMeteorMinViewport = 190.0;

/// Meteor falling: The "out-of-frame moment" (milliseconds) of each word is the moment when the
/// word floats out of the grid.
///
/// The time base is the moment when the word is sung (`endTime`). The timeline itself has cut off
/// the silence between sentences at the end of the line (see [tailGapMsFor]), so the last word will
/// not float until the next sentence is opened; here, there is only a layer of upper limit bottom
/// to prevent individual lyrics (such as the last line that has been manually filled in) from still
/// pressing the last word at the end of the line.
///
/// ⚠️ Don’t “advance” the whole sentence: that will cause it to fly away before the last word is
/// sung (it will fall before the word is sung). Advancement can only be accounted for by the blank
/// space at the end of the timeline, and the amount is very small.
///
/// ⚠️ The inline painter must use **the same timetable** (see `meteorEscapeMs` of
/// [_MotionLinePainter]): otherwise, the complete word will be drawn in the line according to
/// endTime, and another one will be drawn on the falling layer, and the same word will be divided
/// into two.
List<int> meteorEscapeMs(LyricLineTimeline tl) {
  final n = tl.graphemes.length;
  if (n == 0) return const [];
  final endMs = tl.lineEnd.inMilliseconds;
  final lineMs = endMs - tl.lineStart.inMilliseconds;
  // Upper limit: The entire sentence must be completed within this sentence, and the last word cannot be pressed into the opening of the next sentence.
  final capMs = lineMs > 0 ? (endMs - tailGapMsFor(lineMs)).toDouble() : null;

  final out = <int>[];
  var prevMs = -double.infinity;
  for (var i = 0; i < n; i++) {
    final g = tl.graphemes[i];
    final start = g.startTime.inMilliseconds.toDouble();
    final end = g.endTime.inMilliseconds.toDouble();
    var ms = (capMs == null) ? end : math.min(end, capMs);
    // Do not start singing earlier than the original word: the word-by-word lyrics are true to word time, and it is ugly to see the words drift away before they are spoken.
    if (ms < start) ms = start;
    if (ms <= prevMs) ms = prevMs + 1;
    prevMs = ms;
    out.add(ms.round());
  }
  return out;
}

/// Near-critical damping spring curve: the displacement slides smoothly from 0 to 1, with a minimal
/// rebound in the middle. For ScrollController.animateTo, out-of-bounds bounce is handled by
/// rolling physics.
class _SpringCurve extends Curve {
  const _SpringCurve();

  @override
  double transform(double t) {
    const zeta = 0.7;
    const omega = 13.0;
    final wd = omega * math.sqrt(1 - zeta * zeta);
    final env = math.exp(-zeta * omega * t);
    final v =
        1 - env * (math.cos(wd * t) + (zeta * omega / wd) * math.sin(wd * t));
    return v.clamp(0.0, 1.2);
  }
}

/// A set of stylistic visual parameters (drawing on the look and feel of each lyric animation in
/// folia-major).
class _StyleProfile {
  final double fontSize;
  final double lineHeight;

  /// Glow of sung parts (shadows blur radius, 0 = off; two layers simulating folia's near/far
  /// BlurFilter).
  final double glowNear;
  final double glowFar;

  /// Line spacing (dp).
  final double rowGap;

  /// Font weight (PV uses w800 to enhance presence).
  final FontWeight weight;

  /// "Current word" multiplier (valid when >1). The sung words are played in sin according to the
  /// progress of the words: the largest number in the word, the first and last numbers are 1, and
  /// there is no switching for hard cutting. The equally divided timeline of ordinary LRC also
  /// takes effect (except for classic: classic scans the timeline without real word level sentence
  /// by sentence, without false playback by word, see _buildLineItem / single line view).
  final double charZoom;

  /// Typewriter mode: Draw a cursor vertical line that flashes with the rhythm to the right of the
  /// current word, without glow or scaling.
  final bool typewriter;

  const _StyleProfile({
    required this.fontSize,
    required this.lineHeight,
    required this.glowNear,
    required this.glowFar,
    required this.rowGap,
    this.weight = FontWeight.w600,
    this.charZoom = 1.0,
    this.typewriter = false,
  });

  /// Replace only a few fields: Mixed mode should retain the font weight/glow/bounce of each style,
  /// and only unify the font size and line height (see [_LyricsViewWidgetState._profileForLine]).
  _StyleProfile copyWith({double? fontSize, double? lineHeight}) {
    return _StyleProfile(
      fontSize: fontSize ?? this.fontSize,
      lineHeight: lineHeight ?? this.lineHeight,
      glowNear: glowNear,
      glowFar: glowFar,
      rowGap: rowGap,
      weight: weight,
      charZoom: charZoom,
      typewriter: typewriter,
    );
  }
}

/// Dynamic lyrics display component (referring to folia's "Monet word-by-word scanning" look and
/// feel, implemented purely with Flutter's built-in capabilities).
///
/// characteristic:
/// - Word by word/sub-word level smooth sweeping: first draw the entire line with a neutral color, and then crop the sung part into an accent color according to the current progress.
/// Supports automatic line wrapping (multiple visual lines are cropped line by line).
/// - Distance attenuation tone: The current row is fully brightened + accent color, and adjacent rows reduce opacity and shrink according to distance.
/// - Spring scrolling: Use a spring curve to smoothly scroll to the center of the viewport when the current row is switched.
/// - Progress interpolation: The position stream is not frame rate, and when [isPlaying] is true, it is interpolated according to the wall clock to get a silky sweep.
/// - Multiple animation styles ([style]): classic/typewriter/meteor/pv/echo/mixed.
/// Where [LyricAnimationStyle.mixed] is an independent style but no single form:
/// Each lyric is randomly presented with one of the built-in styles in [kLyricMixedStylePool] (random,
/// The whole song is fixed), one sentence is one at a time; it is not an overall switch between multiple styles.
class LyricsViewWidget extends StatefulWidget {
  final List<LyricLine> lyrics;
  final Duration position;
  final Color accentColor;
  final LyricAnimationStyle style;

  /// is playing. When it is true, position is interpolated according to the wall clock to obtain a
  /// frame-level smooth word-by-word sweep; when it is false (pause), [position] is used directly
  /// and stops redrawing frame by frame to save power.
  final bool isPlaying;
  final void Function(Duration)? onSeek;

  const LyricsViewWidget({
    super.key,
    required this.lyrics,
    required this.position,
    required this.accentColor,
    this.style = LyricAnimationStyle.classic,
    this.isPlaying = true,
    this.onSeek,
  });

  @override
  State<LyricsViewWidget> createState() => _LyricsViewWidgetState();
}

/// The position of a word boundary in the typesetting coordinate system: [x] is the horizontal
/// offset, [line] is the visual line to which it belongs.
class _Boundary {
  final double x;
  final int line;
  const _Boundary(this.x, this.line);
}

/// The right edge of the [i]th character (paragraph coordinates, without originX).
///
/// When automatically wrapping the line, the next boundary of the last word at the end of the line
/// belongs to the **next visual line**, and its At this time, the right edge of the visual line is
/// selected instead.
double _glyphRightX(
  List<_Boundary> boundaries,
  List<ui.LineMetrics> metrics,
  int i,
) {
  final b = boundaries[i];
  // There is no next boundary for the last word: directly take the right edge of the visual line to avoid i+1 from crossing the boundary.
  // (When the lyrics reach the last word at the end of the sentence, fill.index == length-1 will trigger RangeError).
  if (i + 1 < boundaries.length) {
    final b2 = boundaries[i + 1];
    if (b2.line == b.line) return b2.x;
  }
  final line = b.line.clamp(0, metrics.length - 1);
  return metrics[line].left + metrics[line].width;
}

/// The center x of the [i]th word (paragraph coordinates, without originX).
double _glyphCenterX(
  List<_Boundary> boundaries,
  List<ui.LineMetrics> metrics,
  int i,
) => (boundaries[i].x + _glyphRightX(boundaries, metrics, i)) / 2;

/// Draw a PV four-ray flash point (outer soft light + main star + white star core).
///
/// [r] is the current outer edge radius, [alpha] is the overall intensity (0~1), [currentColor] is
/// the "current playback" color. The PV view, the list view in fusion mode and the single-row slots
/// share the same drawing method, and only the radius growth curve is determined on the calling
/// side (the visual size is different).
void _drawPvStar(
  Canvas canvas,
  Offset center,
  double r,
  double alpha,
  Color currentColor,
) {
  canvas.save();
  canvas.translate(center.dx, center.dy);
  canvas.drawCircle(
    Offset.zero,
    r * 0.55,
    Paint()..color = currentColor.withValues(alpha: 0.22 * alpha),
  );
  final wdt = r * 0.20;
  final star = Path()
    ..moveTo(0, -r)
    ..lineTo(wdt, -wdt)
    ..lineTo(r, 0)
    ..lineTo(wdt, wdt)
    ..lineTo(0, r)
    ..lineTo(-wdt, wdt)
    ..lineTo(-r, 0)
    ..lineTo(-wdt, -wdt)
    ..close();
  canvas.drawPath(
    star,
    Paint()..color = currentColor.withValues(alpha: 0.85 * alpha),
  );
  final core = r * 0.42;
  final cw = core * 0.22;
  final coreStar = Path()
    ..moveTo(0, -core)
    ..lineTo(cw, -cw)
    ..lineTo(core, 0)
    ..lineTo(cw, cw)
    ..lineTo(0, core)
    ..lineTo(-cw, cw)
    ..lineTo(-core, 0)
    ..lineTo(-cw, -cw)
    ..close();
  canvas.drawPath(
    coreStar,
    Paint()..color = Colors.white.withValues(alpha: 0.9 * alpha),
  );
  canvas.restore();
}

/// The typesetting result after measuring a line of lyrics (cached across frames to avoid re-layout
/// every frame).
class _MeasuredLine {
  final String text;
  final String colorSig;
  final TextPainter base;
  final TextPainter highlight;

  /// "Current playing" color for the entire line painter: only classic+line by line (without
  /// word-level timeline) is required (when line-level three-state coloring is used for the entire
  /// line of the current line, the current color is used, see [_SweepPainter.lineStatePainter]).
  /// The remaining styles are null - the current color is assumed by the "current word play", so no
  /// layout is wasted.
  final TextPainter? currentLine;

  final List<ui.LineMetrics> metrics;

  /// Aligned with [metrics]: the upper and lower boundaries of each visual line (derived
  /// cumulatively from height, this SDK's LineMetrics has no top/bottom field).
  final List<double> lineTops;
  final List<double> lineBottoms;

  /// Horizontal position of each word boundary, length = graphemes.length + 1.
  final List<_Boundary> boundaries;

  /// The offset of the left edge of the text relative to the left edge of the drawing area: the
  /// TextPainter of this SDK will shrink-to-fit (paragraph width = text width) for textAlign:center
  /// + layout(maxWidth), and the painted text will be left aligned at offset - the caller needs to
  /// add this offset to the center. The x of [boundaries] and the left of [metrics] are both
  /// paragraph coordinates (starting from 0).
  final double originX;

  const _MeasuredLine({
    required this.text,
    required this.colorSig,
    required this.base,
    required this.highlight,
    this.currentLine,
    required this.metrics,
    required this.lineTops,
    required this.lineBottoms,
    required this.boundaries,
    this.originX = 0,
  });
}

// ── PV (text PV) animation data ──────────────────────────────────────────────

/// Cloud chamber track particles.
class _PvParticle {
  Offset pos;
  Offset vel;
  double life;
  double age = 0;
  final double size;

  _PvParticle({
    required this.pos,
    required this.vel,
    required this.life,
    required this.size,
  });
}

/// The four-pointed flash point when singing to the completion of a word.
class _PvSparkle {
  final Offset pos;
  double age = 0;
  _PvSparkle(this.pos);
}

/// The starting point of the new line's fly-in (offset from end point + initial rotation).
class _PvFlyFrom {
  final Offset offset;
  final double rot;
  const _PvFlyFrom(this.offset, this.rot);
}

// ── ECHO (Echo Shard) animation data ───────────────────────────────────────────

/// The fragments of hollow words exploded from the lyrics.
class _EchoFragment {
  Offset pos;
  Offset vel;
  double rot;
  double rotVel;
  final double scale;
  double age = 0;
  final double life;
  final double phase;
  final String char;

  _EchoFragment({
    required this.pos,
    required this.vel,
    required this.rot,
    required this.rotVel,
    required this.scale,
    required this.life,
    required this.phase,
    required this.char,
  });
}

// ── Meteor Fall: The falling layer is stacked with the bottom ─────────────────────────────────────────

/// A word is floating from the grid to the bottom of the screen.
///
/// The starting point is its true position in the lyrics line, and the end point is the stacked
/// position at the bottom of the screen; the middle is not a straight line: there is a main drift +
/// blade-like swing in the horizontal direction (converging to 0, ensuring that it falls exactly on
/// the stacked position), slight undulations in the vertical direction, and slow rotation at the
/// same time. All random quantities are fixed at one time when launched, and then only follow the
/// progress of the song. Go ⇒ When paused, the whole piece of falling words will stop.
class _MeteorLeaf {
  final String char;
  final double fromX;
  final double fromY;
  final double toX;
  final double toY;

  /// Lateral swing/phase.
  final double swayAmp;
  final double swayPhase;

  /// Longitudinal fluctuation amplitude/phase.
  final double bobAmp;
  final double bobPhase;

  /// The difference between the starting angle and the entire segment (radians, can be positive or
  /// negative).
  final double rotStart;
  final double rotSpan;

  /// Time of emission (= `endTime` of this word, milliseconds). The falling progress starts from
  /// this moment.
  final int spawnMs;

  const _MeteorLeaf({
    required this.char,
    required this.fromX,
    required this.fromY,
    required this.toX,
    required this.toY,
    required this.swayAmp,
    required this.swayPhase,
    required this.bobAmp,
    required this.bobPhase,
    required this.rotStart,
    required this.rotSpan,
    required this.spawnMs,
  });
}

/// A word has fallen to the bottom of the screen and entered the stack (position/angle/zoom are all
/// frozen).
class _MeteorPiled {
  final String char;
  final double x;
  final double y;
  final double rot;
  final double scale;

  const _MeteorPiled({
    required this.char,
    required this.x,
    required this.y,
    required this.rot,
    required this.scale,
  });
}

class _LyricsViewWidgetState extends State<LyricsViewWidget>
    with SingleTickerProviderStateMixin {
  final ScrollController _scrollController = ScrollController();
  late List<GlobalKey> _itemKeys;
  int _currentLineIndex = -1;
  bool _isUserScrolling = false;

  /// First frame/lazy loading centering retry count: When the current row has not been laid out
  /// (context==null), the rough positioning is estimated first, and the real RenderBox is obtained
  /// in the next frame and then fine-tuned to avoid the view from stopping when the playback is not
  /// at the beginning.
  int _scrollRetries = 0;

  /// Line-by-line timeline (aligned with lyrics).
  late List<LyricLineTimeline> _timelines;

  /// Typesetting cache: index -> _MeasuredLine. Cleared when width/theme color/style changes.
  final Map<int, _MeasuredLine> _measureCache = {};
  double _measureMaxWidth = -1;

  // ── Mixed mode: Phrase-by-phrase style plan (one-time schedule, read-only for the entire song) ─────────────
  List<LyricAnimationStyle> _mixedPlan = const [];
  String _mixedPlanSig = '';

  /// The entrance animation number of the current sentence in mixed mode (0=fade up and move
  /// up/1=zoom and pop in/2=right slide in), one is randomly thrown when the line breaks, so that
  /// each sentence enters the stage in a different way.
  int _mixedEnterKind = 0;

  /// Progress interpolation status.
  late Duration _lastPos;
  late DateTime _lastPosWallClock;
  late Duration _lastRenderedPos;

  /// Redraw frame by frame, driver scan word by word.
  late final Ticker _ticker;

  // ── The layout context of the latest build (used to convert screen coordinates in ticker) ────────────
  double _lastMaxWidth = 300;
  _StyleProfile _lastProfile = const _StyleProfile(
    fontSize: 21,
    lineHeight: 1.42,
    glowNear: 0,
    glowFar: 0,
    rowGap: 8,
  );
  double _lastViewportH = 400;
  double _lastViewportW = 300;

  // ── Meteor fall: falling layer + bottom stack ────────────────────────────────────
  final List<_MeteorLeaf> _meteorLeaves = [];

  /// The words that have settled and been baked into [_meteorPicture] (oldest beyond
  /// [_kMeteorStackCap]).
  final List<_MeteorPiled> _meteorPiled = [];

  /// How many pieces have fallen into each column of the bottom stack (rotate the layers, see
  /// [_spawnMeteorLeaf]).
  final List<int> _meteorColHeights = List<int>.filled(_kMeteorPileCols, 0);

  /// Each sentence has been emitted to the number of words: `line number -> number of words emitted`.
  final Map<int, int> _meteorLaunched = {};

  /// The current line number of the previous frame: When cutting the sentence, you need to go back
  /// and send out the last word of the previous line (the last word `endTime` is exactly equal to
  /// the starting point of the next line, and it is no longer the "current line" after turning the
  /// page).
  int _meteorPrevLine = -1;

  /// The screen coordinates of the last word are cached (only the most recent current line is
  /// kept).
  ///
  /// When turning pages for reissue, the old row may not be able to get the RenderBox (scroll out
  /// of the screen, or the blending mode switches to the PV stage in the center of the entire
  /// sentence ⇒ the list item is no longer built). In this case, use the last word position noted
  /// in the previous frame to make sure.
  int _meteorTailLine = -1;
  Offset? _meteorTailPos;

  /// Off-grid timetable cache for each row (see [meteorEscapeMs]): the inline renderer and the
  /// emission logic share the same one to avoid time inconsistency caused by calculating it twice
  /// in both places.
  final Map<int, List<int>> _meteorEscape = {};

  /// The baked result of the settled layer.
  ui.Picture? _meteorPicture;
  String _meteorPictureSig = '';

  /// Finalized layer version number: +1 for each dropped/cleared layer, used to determine whether
  /// to re-record.
  int _meteorPileVersion = 0;

  /// Single-character painter cache of falling characters (by character|transparency bucket).
  final Map<String, TextPainter> _meteorGlyphCache = {};
  String _meteorGlyphSig = '';

  /// Whether the current viewport is high enough, you can do "floating to the bottom of the screen
  /// + stacking".
  ///
  /// Written by build, the in-line renderer decides accordingly "whether the finished words will
  /// remain in the line and fall for a section, or whether they will be passed directly to the
  /// falling layer" - both must be turned on and off at the same time, otherwise the words will
  /// disappear out of thin air.
  bool _meteorEscapes = false;

  // ── PV animation status ────────────────────────────────────────────────────
  double _pvClock = 0;
  DateTime? _pvLastFrame;

  /// PV reveal progress (0..1): 0 = starts flying in word by word, 1 = whole sentence falls into
  /// place.
  double _pvRevealT = 1;
  double _pvRevealStart = 0;

  /// The display time of this row (seconds): adaptive according to the row duration - short rows
  /// are faster, long rows are slower.
  double _pvRevealDur = 0.6;

  /// The number of words that have flown into position (cloud chamber tracks are generated based on
  /// the timing of positioning).
  int _pvRevealed = 0;
  int _pvPrevLine = -1;
  int _pvFillIndex = 0;
  final List<_PvParticle> _pvParticles = [];
  final List<_PvSparkle> _pvSparkles = [];
  final math.Random _rng = math.Random(7);

  /// Dedicated random source for sentence-by-sentence style planning: no fixed seeds are needed,
  /// ensuring that the "random one for each sentence" combination is different every time you enter
  /// the venue/each song (particles are still kept stable with [_rng] with seeds).
  final math.Random _planRng = math.Random();
  List<_PvFlyFrom> _pvFlyFrom = const [];
  final Map<String, TextPainter> _pvGlyphCache = {};
  String _pvGlyphSig = '';
  final Map<String, TextPainter> _pvDimCache = {};
  String _pvDimSig = '';

  // ── Current word amplification (word-by-word lyrics) painter cache ────────────────────────────────
  final Map<String, TextPainter> _zoomGlyphCache = {};
  String _zoomGlyphSig = '';

  /// Glyph cache for literal redraw styles (meteor/drop~wave) (see [_MotionLinePainter]).
  final _GlyphTextCache _motionGlyphs = _GlyphTextCache();

  /// The single word painter (highlight style, original font size) of the current word is cached
  /// according to character|style and is only constructed once when it becomes the current word to
  /// avoid layout in each frame.
  TextPainter _zoomGlyphPainter(String ch, _StyleProfile p) {
    final sig =
        '${p.fontSize}|${p.weight}|${_playedColor.toARGB32()}|${_currentColor.toARGB32()}';
    if (_zoomGlyphSig != sig) {
      _zoomGlyphCache.clear();
      _zoomGlyphSig = sig;
    }
    var tp = _zoomGlyphCache[ch];
    if (tp == null) {
      tp = TextPainter(
        text: TextSpan(text: ch, style: _currentTextStyle(p)),
        textDirection: TextDirection.ltr,
      )..layout();
      if (_zoomGlyphCache.length > 200) _zoomGlyphCache.clear();
      _zoomGlyphCache[ch] = tp;
    }
    return tp;
  }

  // ── ECHO Animation status ─────────────────────────────────────────────────
  final List<_EchoFragment> _echoFragments = [];
  int _echoLine = -1;
  int _echoSpawned = 0;
  final Map<String, _EchoPicture> _echoPictures = {};
  String _echoPictureSig = '';

  @override
  void initState() {
    super.initState();
    _itemKeys = List.generate(widget.lyrics.length, (_) => GlobalKey());
    _timelines = _buildTimelines(widget.lyrics);
    _lastPos = widget.position;
    _lastPosWallClock = DateTime.now();
    _lastRenderedPos = widget.position;
    _updateCurrentIndices();
    _ticker = Ticker(_onTick);
    _ticker.start();
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _scrollToCurrentLine(animate: false),
    );
  }

  List<LyricLineTimeline> _buildTimelines(List<LyricLine> lines) {
    return List.generate(
      lines.length,
      (i) => buildLineTimeline(lines[i], lineEndForIndex(lines, i)),
    );
  }

  // ── Mixed mode: Sentence-by-sentence style (random one for each sentence, fixed for the whole song) ────────────────────

  /// The plan is rearranged only when the lyrics list changes; the same lyrics are reused during
  /// the entire playback of the song.
  ///
  /// ⚠️ The plan must not be to reroll every line break/frame: rerolling will change the font size
  /// and line height of the sentence, thereby invalidating the measurement signature (reformatting
  /// of the entire list) + scroll target jumping (shown as "reloading to the first line").
  void _ensureMixedPlan() {
    if (widget.style != LyricAnimationStyle.mixed) {
      if (_mixedPlanSig.isNotEmpty) {
        _mixedPlan = const [];
        _mixedPlanSig = '';
      }
      return;
    }
    final lines = widget.lyrics;
    final sig = lines.isEmpty
        ? '0'
        : '${lines.length}|${lines.first.text}|${lines.last.text}';
    if (sig == _mixedPlanSig) return;
    _mixedPlanSig = sig;
    _mixedPlan = buildMixedStylePlan(lines.length, _planRng);
    // The plan may change as soon as the row height changes ⇒ Clear the layout cache once (only once for each song).
    _measureCache.clear();
  }

  /// The actual style used in sentence [index]: only the blending mode is different sentence by
  /// sentence, and the rest of the styles are consistent globally.
  LyricAnimationStyle _styleForLine(int index) {
    if (widget.style != LyricAnimationStyle.mixed) return widget.style;
    if (index < 0 || index >= _mixedPlan.length) return widget.style;
    return _mixedPlan[index];
  }

  /// Typesetting parameters of sentence [index] (in mixed mode, each sentence can have different
  /// styles of font size/glow/weight).
  ///
  /// ⚠️ The mixed mode will unify **font sizes into the same file**: Previously, only "Text PV /
  /// Immersive Giant Screen / Echo Fragment" was obviously too large due to the huge font budget of
  /// `vh/11~vh/13`. The other styles were only 20~22, and the jumps from sentence to sentence
  /// looked very uneven. The stage only displays the current sentence at a time, and unified
  /// amplification will not squeeze other lines; each style still retains its own
  /// weight/glow/bounce, so the sense of difference is not lost.
  _StyleProfile _profileForLine(int index) {
    final style = _styleForLine(index);
    final base = _profileForStyle(style, _lastViewportH);
    if (widget.style != LyricAnimationStyle.mixed) return base;
    return base.copyWith(
      fontSize: _mixedUnifiedFontSize(_lastViewportH),
      lineHeight: 1.30,
    );
  }

  /// The unified font size of the mixed stage: the same size as the original giant font size of
  /// "Text PV" (vh/11, 30~40).
  double _mixedUnifiedFontSize(double viewportHeight) =>
      (viewportHeight / 11.0).clamp(30.0, 40.0);

  void _onTick(Duration elapsed) {
    if (!mounted || widget.lyrics.isEmpty) return;
    final pos = _interpolatedPosition();
    // There is no need to redraw when paused and the progress has not changed; but PV/ECHO continues to drive when there is an animation that has not ended.
    final animating = _animationsActive();
    if (!widget.isPlaying && pos == _lastRenderedPos && !animating) return;
    _lastRenderedPos = pos;

    final now = DateTime.now();
    final dt = _pvLastFrame == null
        ? 0.0
        : (now.difference(_pvLastFrame!).inMicroseconds / 1e6).clamp(0.0, 0.05);
    _pvLastFrame = now;

    // Wall Clock Seconds: Driving everything "bound to the playback process" - PV breathing/revealing, sentence level movement
    // Breathe and float. Advance only during playback, when paused these movements should come to rest along with the lyrics.
    if (widget.isPlaying) _pvClock += dt;

    if (_currentLineIndex != _pvPrevLine) {
      _onLineSwitched(_pvPrevLine, _currentLineIndex);
      _pvPrevLine = _currentLineIndex;
    }

    switch (widget.style) {
      case LyricAnimationStyle.pv:
        _updatePvRevealT();
        _updatePv(pos, dt);
      case LyricAnimationStyle.echo:
        _updateEcho(pos, dt);
      case LyricAnimationStyle.mixed:
        // Mixed mode: Whichever style is selected for the current sentence, whichever set of animation effects will be used - the PV sentence will run the complete text
        // PV (flying into the reveal + cloud chamber track + singing four-pointed flash point), ECHO sentence walking hollow word fragments,
        // The other styles directly use the list item's own renderer (word-by-word animations are all in the drawing layer).
        // The road that has not yet been run will continue to age before it can end, otherwise _animationsActive()
        // Always true ⇒ Redraw frame by frame after pause.
        switch (_styleForLine(_currentLineIndex)) {
          case LyricAnimationStyle.pv:
            _updatePvRevealT();
            _updatePv(pos, dt);
            _ageEchoFragments(dt);
          case LyricAnimationStyle.echo:
            _updateEcho(pos, dt);
            _agePvFx(dt);
          default:
            _agePvFx(dt);
            _ageEchoFragments(dt);
        }
      default:
        break;
    }
    // Meteor falling: launch / fall / settle and stack (does not interfere with the above sets of animation effects).
    _updateMeteor(pos);
    setState(() {});
  }

  bool _animationsActive() =>
      _pvParticles.isNotEmpty ||
      _pvSparkles.isNotEmpty ||
      _pvRevealT < 1 ||
      _echoFragments.isNotEmpty;

  void _updatePvRevealT() {
    if (_pvRevealDur <= 0) {
      _pvRevealT = 1;
      return;
    }
    _pvRevealT = ((_pvClock - _pvRevealStart) / _pvRevealDur).clamp(0.0, 1.0);
  }

  /// Whether you are currently on the "PV stage with the entire sentence centered": pure PV style,
  /// or the current sentence in mixed mode happens to draw PV (in this case, the stage is directly
  /// paved with [_PvPainter] instead of a list entry).
  ///
  /// The word coordinate conversion of the two layouts is completely different (the former
  /// calculates according to the center of the canvas, while the latter calculates the RenderBox
  /// position of the list item), so when generating particles/flash points, one must choose one
  /// based on this.
  bool _pvCenteredStage() =>
      widget.style == LyricAnimationStyle.pv ||
      (widget.style == LyricAnimationStyle.mixed &&
          _styleForLine(_currentLineIndex) == LyricAnimationStyle.pv);

  /// During playback, position is interpolated according to the wall clock; and clamped to the end
  /// of the current line to avoid overshooting between two position streams.
  Duration _interpolatedPosition() {
    if (!widget.isPlaying) return widget.position;
    final elapsed = DateTime.now().difference(_lastPosWallClock);
    var est = _lastPos + elapsed;
    final clampEnd = _clampEnd();
    if (clampEnd != null && est > clampEnd) est = clampEnd;
    if (est < _lastPos) est = _lastPos;
    return est;
  }

  Duration? _clampEnd() {
    if (_timelines.isEmpty) return null;
    if (_currentLineIndex < 0) return _timelines.first.lineStart;
    if (_currentLineIndex < _timelines.length) {
      return _timelines[_currentLineIndex].lineEnd;
    }
    return null;
  }

  void _updateCurrentIndices() {
    _currentLineIndex = LyricParser.findCurrentLineIndex(
      widget.lyrics,
      widget.position,
    );
  }

  // ── PV / ECHO Frame update ───────────────────────────────────────────────

  void _onLineSwitched(int prev, int cur) {
    // ⚠️ In mixed mode, you must also go through this section when the current sentence draws PV: before, you only looked at widget.style,
    // Mixed mode PV sentences cannot get _pvFlyFrom/revealing progress, revealing in _PvPainter
    // Always false ⇒ The entire sentence falls directly into place without flying in - this is exactly the "text PV in mixed mode"
    // The root cause is that the effect is not shown.”
    if (widget.style == LyricAnimationStyle.pv ||
        (widget.style == LyricAnimationStyle.mixed &&
            _styleForLine(cur) == LyricAnimationStyle.pv)) {
      // Only the current playback line will be displayed; change the line and restart "Word by word fly-in display".
      _pvFlyFrom = _buildFlyFrom(cur);
      _pvRevealStart = _pvClock;
      _pvRevealT = 0;
      _pvRevealed = 0;
      _pvFillIndex = 0;
      // The display duration adapts to the length of the line: short lines are faster, long lines are slower; capped at 1.2s to avoid procrastination.
      // The minimum guarantee time is 0.35s to ensure that the flying in process can be perceived. There is no word to fly in the empty line, just put the whole line into place.
      final tl = (cur >= 0 && cur < _timelines.length) ? _timelines[cur] : null;
      if (tl == null || tl.isEmpty) {
        _pvRevealT = 1;
      } else {
        final lineMs = tl.lineEnd.inMilliseconds - tl.lineStart.inMilliseconds;
        _pvRevealDur = (lineMs / 1000.0 * 0.4).clamp(0.35, 1.2);
      }
    }
    if (widget.style == LyricAnimationStyle.echo ||
        widget.style == LyricAnimationStyle.mixed) {
      _echoLine = cur;
      _echoSpawned = 0;
      // ECHO The fragments only belong to the current playback line: new line clears the remaining fragments of the old line.
      _echoFragments.clear();
    }
    // Mixing mode: Clear all the special effects of the previous sentence and reset the singing baseline when changing the line——
    // The styles of the two sentences may be different (the PV sentence has particles, the ECHO sentence has fragments), and the residues will cross styles.
    // Freeze causes _animationsActive() to never return to zero ⇒ Pause still redrawing frame by frame.
    if (widget.style == LyricAnimationStyle.mixed) {
      // The previous sentence is PV, but the change is fast and the reveal has not finished yet: there is no reset here, _pvRevealT will be forever
      // Stop at <1 ⇒ _animationsActive() is always true ⇒ Redraw frame by frame after pausing.
      if (_styleForLine(cur) != LyricAnimationStyle.pv) {
        _pvRevealT = 1;
        _pvFlyFrom = const [];
      }
      _pvFillIndex = 0;
      _pvSparkles.clear();
      _pvParticles.clear();
      _echoLine = cur;
      _echoSpawned = 0;
      _echoFragments.clear();
      // Line breaks randomly select an entrance animation (independent of the sentence-by-sentence visual style) to avoid the same routine every sentence.
      _mixedEnterKind = _planRng.nextInt(3);
    }
  }

  List<_PvFlyFrom> _buildFlyFrom(int cur) {
    if (cur < 0 || cur >= _timelines.length || _timelines[cur].isEmpty) {
      return const [];
    }
    final n = _timelines[cur].graphemes.length;
    return List.generate(n, (i) {
      // The displacement is moderately convergent: flying in is the transition from "Special Effects → Lyrics". If the amplitude is too large, it will appear scattered.
      final dx = (_rng.nextDouble() - 0.5) * 140;
      final dy = -90 - _rng.nextDouble() * 130;
      return _PvFlyFrom(Offset(dx, dy), (_rng.nextDouble() - 0.5) * 0.6);
    });
  }

  /// The local progress of the i-th word in the PV reveal (0 = not started, 1 = in position). Words
  /// and words fly in at staggered peaks: the first 62% of the time is spent on staggered peak
  /// spread, each word flies in 38%, and the last word is in place just at the end of reveal.
  double _pvCharProgress(int i, int n) {
    if (n <= 0) return 1;
    const spread = 0.62;
    const charDur = 0.38;
    final start = (i / n) * spread;
    return ((_pvRevealT - start) / charDur).clamp(0.0, 1.0);
  }

  /// Cubic Bezier: Flying from the scattered starting point to the end point, the control point
  /// brings a throwing arc.
  Offset _flyPos(double fx, double fy, Offset delta, double t) {
    if (t >= 1) return Offset(fx, fy);
    final p0 = Offset(fx, fy) + delta;
    final p1 = Offset(p0.dx, p0.dy + 90);
    final p2 = Offset(fx, fy - 50);
    final u = 1 - t;
    final x =
        u * u * u * p0.dx +
        3 * u * u * t * p1.dx +
        3 * u * t * t * p2.dx +
        t * t * t * fx;
    final y =
        u * u * u * p0.dy +
        3 * u * u * t * p1.dy +
        3 * u * t * t * p2.dy +
        t * t * t * fy;
    return Offset(x, y);
  }

  void _updatePv(Duration pos, double dt) {
    final idx = _currentLineIndex;
    final timeline = (idx >= 0 && idx < _timelines.length)
        ? _timelines[idx]
        : null;
    if (timeline != null && !timeline.isEmpty) {
      final fill = graphemeFillAt(timeline, pos);
      if (fill.index < _pvFillIndex) _pvFillIndex = fill.index;
      if (fill.index > _pvFillIndex) {
        // Singing each new word will trigger the Flash Point + Cloud Chamber Trail at that word position (immediate feedback instead of
        // Wait until the entire line is sung to see the animation effect); while the seek is in progress, the scanned words will be completed at once.
        for (
          var i = _pvFillIndex;
          i < fill.index && i < timeline.graphemes.length;
          i++
        ) {
          _spawnPvSparkle(timeline, i);
          _spawnPvTrail(timeline, i);
        }
        _pvFillIndex = fill.index;
      }
      // Reveal fly-in: Each time a new word is put into place, a cluster of cloud chamber trails is generated in its position, allowing "Special Effects →
      // There is a clear rhythm point in the transition of "the entire lyrics" (play as soon as you are in position, without waiting for the song to be sung).
      if (_pvRevealT < 1 && _pvFlyFrom.isNotEmpty) {
        final m = math.min(_pvFlyFrom.length, timeline.graphemes.length);
        var arrived = 0;
        for (var i = 0; i < m; i++) {
          if (_pvCharProgress(i, m) >= 1) arrived = i + 1;
        }
        for (var i = _pvRevealed; i < arrived; i++) {
          _spawnPvTrail(timeline, i);
        }
        if (arrived > _pvRevealed) _pvRevealed = arrived;
      }
    }
    _agePvFx(dt);
  }

  /// PV particle/flash point aging (when switching to the next sentence in mixed mode without PV
  /// special effects, you must also let it run out of life, otherwise it will stay permanently ⇒ It
  /// will still be redrawn frame by frame after pausing).
  void _agePvFx(double dt) {
    for (final p in _pvParticles) {
      p.pos += p.vel * dt;
      p.age += dt;
    }
    _pvParticles.removeWhere((p) => p.age >= p.life);
    for (final s in _pvSparkles) {
      s.age += dt;
    }
    _pvSparkles.removeWhere((s) => s.age >= _kPvSparkleLife);
  }

  /// The position of the [i]th word center in the component coordinate system in list view (not PV
  /// single sentence view).
  ///
  /// The PV view is an independent layout that "centers the whole sentence", and the flash
  /// point/trace can be directly calculated using measurement; the fusion mode uses a list, and the
  /// actual position of the word in the scrolling list must be converted by RenderBox (same origin
  /// as the ECHO fragment), and null is returned when the list item has not been laid out.
  Offset? _listGlyphCenter(_MeasuredLine measured, int i, {int? lineIndex}) {
    final line = lineIndex ?? _currentLineIndex;
    if (line < 0 || line >= _itemKeys.length) {
      return null;
    }
    final ctx = _itemKeys[line].currentContext;
    final box = ctx?.findRenderObject() as RenderBox?;
    final self = context.findRenderObject() as RenderBox?;
    if (box == null || self == null) return null;
    final o = box.localToGlobal(Offset.zero, ancestor: self);
    final b = measured.boundaries[i];
    // See the _echoGlyphViewportPos annotation for list item structure and vertical centering.
    const padV = 12.0;
    final top = o.dy + padV + 3 + measured.lineTops[b.line];
    final h = measured.lineBottoms[b.line] - measured.lineTops[b.line];
    final cx =
        o.dx +
        _kHPadding +
        measured.originX +
        _glyphCenterX(measured.boundaries, measured.metrics, i);
    return Offset(cx, top + h / 2);
  }

  void _spawnPvSparkle(LyricLineTimeline timeline, int glyphIndex) {
    if (glyphIndex < 0 || glyphIndex >= timeline.graphemes.length) return;
    final measured = _measureFor(
      _currentLineIndex,
      _lastMaxWidth,
      timeline,
      _profileForLine(_currentLineIndex),
      _styleForLine(_currentLineIndex),
    );
    if (glyphIndex + 1 >= measured.boundaries.length) return;
    if (!_pvCenteredStage()) {
      // List view: The word position must be converted from the RenderBox position of the list item.
      // (Once the mixed-mode PV sentence goes to the whole sentence centering canvas, it goes to the centering branch below.)
      final c = _listGlyphCenter(measured, glyphIndex);
      if (c == null) return;
      _pvSparkles.add(_PvSparkle(c));
      if (_pvSparkles.length > 8) _pvSparkles.removeAt(0);
      return;
    }
    final b = measured.boundaries[glyphIndex];
    final originY = math.max(0.0, (_lastViewportH - measured.base.height) / 2);
    // The center of the word at the end of the line is calculated based on the right edge of the visual line (see _glyphRightX).
    final x =
        _kHPadding +
        measured.originX +
        _glyphCenterX(measured.boundaries, measured.metrics, glyphIndex);
    final y =
        originY +
        measured.lineTops[b.line] +
        (measured.lineBottoms[b.line] - measured.lineTops[b.line]) / 2;
    _pvSparkles.add(_PvSparkle(Offset(x, y)));
    if (_pvSparkles.length > 8) _pvSparkles.removeAt(0);
  }

  /// Cloud Chamber Trail: When a certain word is sung, a small cluster of upward floating particles
  /// is generated in the center (PV instant feedback).
  void _spawnPvTrail(LyricLineTimeline timeline, int glyphIndex) {
    if (glyphIndex < 0 || glyphIndex >= timeline.graphemes.length) return;
    final measured = _measureFor(
      _currentLineIndex,
      _lastMaxWidth,
      timeline,
      _profileForLine(_currentLineIndex),
      _styleForLine(_currentLineIndex),
    );
    if (glyphIndex + 1 >= measured.boundaries.length) return;
    double x;
    double y;
    if (!_pvCenteredStage()) {
      final c = _listGlyphCenter(measured, glyphIndex);
      if (c == null) return;
      x = c.dx;
      y = c.dy;
    } else {
      final b = measured.boundaries[glyphIndex];
      final originY = math.max(
        0.0,
        (_lastViewportH - measured.base.height) / 2,
      );
      // The center of the word at the end of the line is calculated based on the right edge of the visual line (see _glyphRightX).
      x =
          _kHPadding +
          measured.originX +
          _glyphCenterX(measured.boundaries, measured.metrics, glyphIndex);
      y =
          originY +
          measured.lineTops[b.line] +
          (measured.lineBottoms[b.line] - measured.lineTops[b.line]) / 2;
    }
    final n = 3 + _rng.nextInt(4);
    for (var k = 0; k < n; k++) {
      if (_pvParticles.length >= 200) break;
      _pvParticles.add(
        _PvParticle(
          pos: Offset(
            x + (_rng.nextDouble() - 0.5) * 10,
            y + (_rng.nextDouble() - 0.5) * 8,
          ),
          vel: Offset(
            (_rng.nextDouble() - 0.5) * 26,
            -18 - _rng.nextDouble() * 30,
          ),
          life: 0.5 + _rng.nextDouble() * 0.5,
          size: 1.2 + _rng.nextDouble() * 1.8,
        ),
      );
    }
  }

  void _updateEcho(Duration pos, double dt) {
    _ageEchoFragments(dt);

    if (!widget.isPlaying) return;
    final idx = _currentLineIndex;
    if (idx < 0 || idx >= _timelines.length) return;
    final timeline = _timelines[idx];
    if (timeline.isEmpty) return;
    final fill = graphemeFillAt(timeline, pos);
    if (idx != _echoLine) {
      _echoLine = idx;
      _echoSpawned = 0;
    }
    if (fill.index < _echoSpawned) _echoSpawned = fill.index;
    if (fill.index <= _echoSpawned) return;
    final measured = _measureFor(
      idx,
      _lastMaxWidth,
      timeline,
      _profileForLine(idx),
      _styleForLine(idx),
    );
    for (
      var i = _echoSpawned;
      i < fill.index && i < timeline.graphemes.length;
      i++
    ) {
      final p = _echoGlyphViewportPos(measured, i);
      if (p == null) continue;
      if (_echoFragments.length >= 28) _echoFragments.removeAt(0);
      _echoFragments.add(
        _EchoFragment(
          char: timeline.graphemes[i].char,
          pos: p,
          vel: Offset(
            (_rng.nextDouble() - 0.5) * 70,
            -50 - _rng.nextDouble() * 70,
          ),
          rot: (_rng.nextDouble() - 0.5) * 0.6,
          rotVel: (_rng.nextDouble() - 0.5) * 1.4,
          scale: 2.0 + _rng.nextDouble() * 1.6,
          life: 2.2 + _rng.nextDouble() * 4.0,
          phase: _rng.nextDouble() * math.pi * 2,
        ),
      );
      _echoSpawned = i + 1;
    }
  }

  /// ECHO fragment aging (same as [_agePvFx]: when the mixed mode switches to the next sentence
  /// without ECHO, the existing fragments must be able to end by themselves).
  void _ageEchoFragments(double dt) {
    for (final f in _echoFragments) {
      f.pos += f.vel * dt;
      f.vel += Offset(math.sin(f.age * 2.2 + f.phase) * 26 * dt, -14 * dt);
      f.rot += f.rotVel * dt;
      f.age += dt;
    }
    _echoFragments.removeWhere((f) => f.age >= f.life);
  }

  /// From the measurement result + the rendering position of the list item, convert the coordinates
  /// of the i-th word in the viewport.
  Offset? _echoGlyphViewportPos(_MeasuredLine m, int i) {
    final ctx = _itemKeys[_currentLineIndex].currentContext;
    final box = ctx?.findRenderObject() as RenderBox?;
    final self = context.findRenderObject() as RenderBox?;
    if (box == null || self == null) return null;
    final o = box.localToGlobal(Offset.zero, ancestor: self);
    final b = m.boundaries[i];
    // List item structure: GestureDetector > AnimatedScale > AnimatedOpacity >
    // Padding(vertical: 12) > CustomPaint(size.height = base.height + 6)，
    // There is also a vertical centering amount of (6/2) inside the renderer.
    const padV = 12.0;
    final top = o.dy + padV + 3 + m.lineTops[b.line];
    final h = m.lineBottoms[b.line] - m.lineTops[b.line];
    return Offset(o.dx + _kHPadding + m.originX + b.x, top + h / 2);
  }

  // ── Meteor fall: falling / stacking ───────────────────────────────────────────

  /// Whether it is necessary to lay a layer of "fall + bottom stack" canvas on the viewport.
  ///
  /// Only "Meteor Falling" and "Mixed Mode" will be used; the mixed mode extracts the style
  /// sentence by sentence, and the sentences that draw the meteor are actually launched. The layer
  /// itself is very light (paint returns directly when there is nothing), so you can make a rough
  /// judgment based on the style, and you don’t have to judge sentence by sentence.
  bool get _meteorOverlayNeeded =>
      widget.style == LyricAnimationStyle.meteor ||
      widget.style == LyricAnimationStyle.mixed;

  /// Launch the word "already sung", and put the floating words into the stack.
  ///
  /// The time base is exactly the same as that of the inline painter (the same [meteorEscapeMs]),
  /// the difference is only in the drop point: the inline canvas is only one line high and cannot
  /// be drawn to the bottom of the screen, so the entire falling process is taken over by
  /// [_MeteorLayerPainter] that covers the viewport, leaving only a layer of traces in the line
  /// (see [_MotionLinePainter._paintMeteor]).
  void _updateMeteor(Duration pos) {
    final idx = _currentLineIndex;
    final prev = _meteorPrevLine;
    _meteorPrevLine = idx;
    if (!_meteorEscapes) return;

    // The frame where the sentence is cut: the previous line is no longer the "current line", and the remaining words (especially the last word) that have not been emitted are
    // No more [_launchMeteorLine] turn. I will reissue it here to ensure that no words will be lost.
    // Always stay in the grid position (used when the frame drops/jumps/the last word happens to be at the end of the line).
    if (prev >= 0 && prev != idx) _flushMeteorLine(prev, pos);
    if (idx < 0) return;
    _launchMeteorLine(idx, pos);

    if (_meteorLeaves.isEmpty) return;
    final nowMs = pos.inMilliseconds;
    var changed = false;
    final flying = <_MeteorLeaf>[];
    for (final leaf in _meteorLeaves) {
      if (nowMs - leaf.spawnMs >= _kMeteorFallMs) {
        _pileMeteorLeaf(leaf);
        changed = true;
      } else {
        flying.add(leaf);
      }
    }
    if (changed) {
      _meteorLeaves
        ..clear()
        ..addAll(flying);
    }
  }

  /// Off-frame timetable for line [idx] (cached, only counted once in the entire song).
  List<int> _escapeMsFor(int idx) {
    if (idx < 0 || idx >= _timelines.length) return const [];
    final hit = _meteorEscape[idx];
    if (hit != null) return hit;
    final list = meteorEscapeMs(_timelines[idx]);
    _meteorEscape[idx] = list;
    return list;
  }

  /// Emit the finished word in line [idx] according to the off-grid timetable, and record the
  /// coordinates of the last word.
  void _launchMeteorLine(int idx, Duration pos) {
    if (idx < 0 || idx >= _timelines.length) return;
    if (_styleForLine(idx) != LyricAnimationStyle.meteor) return;
    final tl = _timelines[idx];
    if (tl.isEmpty) return;

    final escape = _escapeMsFor(idx);
    final profile = _profileForStyle(
      LyricAnimationStyle.meteor,
      _lastViewportH,
    );
    final measured = _measureFor(
      idx,
      _lastMaxWidth,
      tl,
      _profileForLine(idx),
      LyricAnimationStyle.meteor,
    );
    final nowMs = pos.inMilliseconds;
    var launched = _meteorLaunched[idx] ?? 0;
    for (var i = launched; i < tl.graphemes.length; i++) {
      if (nowMs < escape[i]) break;
      final c = _listGlyphCenter(measured, i, lineIndex: idx);
      // Don't fire before the row is laid out (try again in the next frame), otherwise the words will disappear out of thin air.
      if (c == null) break;
      _spawnMeteorLeaf(tl.graphemes[i].char, c, profile, escape[i]);
      launched = i + 1;
    }
    _meteorLaunched[idx] = launched;

    // Note the screen coordinates of the last word: when the sentence is reissued, the old line may have rolled off the screen / no longer build
    // (The blending mode switches to the PV stage where the entire sentence is centered), RenderBox will not be able to get it.
    final last = tl.graphemes.length - 1;
    if (launched <= last) {
      final c = _listGlyphCenter(measured, last, lineIndex: idx);
      if (c != null) {
        _meteorTailLine = idx;
        _meteorTailPos = c;
      }
    }
  }

  /// Send out all the remaining untransmitted words in line [idx] at once (take care of everything
  /// when cutting sentences/jumping broadcasts).
  ///
  /// Difference from [_launchMeteorLine]: Don't look at the timetable - this line has been sung,
  /// and the remaining words must be off the grid regardless of whether they reach the point,
  /// otherwise they will stay in the grid forever.
  void _flushMeteorLine(int idx, Duration pos) {
    if (idx < 0 || idx >= _timelines.length) return;
    if (_styleForLine(idx) != LyricAnimationStyle.meteor) return;
    final tl = _timelines[idx];
    if (tl.isEmpty) return;
    var launched = _meteorLaunched[idx] ?? 0;
    if (launched >= tl.graphemes.length) return;

    final escape = _escapeMsFor(idx);
    final profile = _profileForStyle(
      LyricAnimationStyle.meteor,
      _lastViewportH,
    );
    final measured = _measureFor(
      idx,
      _lastMaxWidth,
      tl,
      _profileForLine(idx),
      LyricAnimationStyle.meteor,
    );
    final nowMs = pos.inMilliseconds;
    for (var i = launched; i < tl.graphemes.length; i++) {
      final last = i == tl.graphemes.length - 1;
      final c =
          _listGlyphCenter(measured, i, lineIndex: idx) ??
          // The last word pocket uses the position noted in the previous frame (see [_launchMeteorLine]).
          (last && _meteorTailLine == idx ? _meteorTailPos : null);
      if (c == null) break;
      _spawnMeteorLeaf(
        tl.graphemes[i].char,
        c,
        profile,
        math.max(nowMs, escape[i]),
      );
      launched = i + 1;
    }
    _meteorLaunched[idx] = launched;
  }

  /// Launch a word into falling words.
  ///
  /// The drop point is the **bottom of the screen** rather than within the line: `fromY` to `toY`
  /// span the entire remaining viewport, so it "floats away" rather than "drops one frame". Lateral
  /// drift + wobble ensures that the trajectory is not a vertical line.
  void _spawnMeteorLeaf(
    String char,
    Offset from,
    _StyleProfile profile,
    int spawnMs,
  ) {
    // Tip: Extremely long sentences/quick jumps do not allow infinite accumulation of words in flight.
    if (_meteorLeaves.length >= 64) return;
    final fs = profile.fontSize;
    final w = math.max(1.0, _lastViewportW);

    // Landing point x: Float randomly to the left and right from the starting point (not falling vertically).
    final drift = (_rng.nextDouble() * 2 - 1) * fs * 1.6;
    final toX = (from.dx + drift)
        .clamp(fs * 0.6, math.max(fs * 0.6, w - fs * 0.6))
        .toDouble();

    // Drop point y: Bottom sorted stack. Rotate the layers within the column (rather than "stop when full") so that any
    // Sometimes new characters have layers to fall into, but they don’t pile up endlessly; if you add a little jitter, they will look scattered.
    final step = fs * 0.62;
    final col = ((toX / w) * _kMeteorPileCols)
        .clamp(0.0, (_kMeteorPileCols - 1).toDouble())
        .floor();
    final level = _meteorColHeights[col] % _kMeteorPileLevels;
    _meteorColHeights[col]++;
    final toY =
        _lastViewportH -
        fs * 0.80 -
        level * step +
        (_rng.nextDouble() - 0.5) * step * 0.42;

    // Slow rotation: The entire section only rotates 0.28~0.70 times in a random direction.
    final turns = 0.28 + _rng.nextDouble() * 0.42;
    final dir = _rng.nextBool() ? 1.0 : -1.0;

    _meteorLeaves.add(
      _MeteorLeaf(
        char: char,
        fromX: from.dx,
        fromY: from.dy,
        toX: toX,
        toY: toY,
        swayAmp: fs * (0.55 + _rng.nextDouble() * 0.85),
        swayPhase: _rng.nextDouble() * math.pi * 2,
        bobAmp: fs * (0.18 + _rng.nextDouble() * 0.22),
        bobPhase: _rng.nextDouble() * math.pi * 2,
        rotStart: (_rng.nextDouble() - 0.5) * 0.5,
        rotSpan: turns * 2 * math.pi * dir,
        spawnMs: spawnMs,
      ),
    );
  }

  /// A word floats to the end: frozen at the point of impact, entering the baked stack.
  void _pileMeteorLeaf(_MeteorLeaf leaf) {
    _meteorPiled.add(
      _MeteorPiled(
        char: leaf.char,
        x: leaf.toX,
        y: leaf.toY,
        rot: leaf.rotStart + leaf.rotSpan,
        scale: _kMeteorLandedScale,
      ),
    );
    if (_meteorPiled.length > _kMeteorStackCap) {
      _meteorPiled.removeRange(0, _meteorPiled.length - _kMeteorStackCap);
    }
    _meteorPileVersion++;
  }

  /// Clear the entire set of falling/stacked status (called when changing songs, changing styles,
  /// fast forwarding and rewinding).
  void _resetMeteor() {
    _meteorLeaves.clear();
    _meteorPiled.clear();
    _meteorLaunched.clear();
    _meteorPrevLine = -1;
    _meteorTailLine = -1;
    _meteorTailPos = null;
    _meteorEscape.clear();
    for (var i = 0; i < _meteorColHeights.length; i++) {
      _meteorColHeights[i] = 0;
    }
    _meteorPileVersion++;
    _meteorPicture?.dispose();
    _meteorPicture = null;
    _meteorPictureSig = '';
  }

  /// Drawing of falling layers: Play back the baked stacked layers first, and then draw the
  /// characters in flight.
  void _paintMeteorLayer(Canvas canvas, Size size) {
    if (_meteorPiled.isEmpty && _meteorLeaves.isEmpty) return;
    final pic = _meteorPictureFor(size);
    if (pic != null) canvas.drawPicture(pic);
    if (_meteorLeaves.isEmpty) return;
    final fs = _profileForStyle(
      LyricAnimationStyle.meteor,
      _lastViewportH,
    ).fontSize;
    final nowMs = _lastRenderedPos.inMilliseconds;
    for (final leaf in _meteorLeaves) {
      _drawMeteorLeaf(canvas, leaf, fs, nowMs);
    }
  }

  /// The settled words are baked into a single layer [ui.Picture].
  ///
  /// ⚠️ This is the key to this special effect running on real devices: the settled words **never
  /// move again**. If dozens or hundreds of words are `TextPainter.paint` one by one every frame,
  /// the frame will inevitably drop in the second half of the long song. After baking into a
  /// picture, there is only one `drawPicture` + a dozen flying words per frame. Only if "new words
  /// have been finalized/viewport size has changed/color matching has changed" will the recording
  /// be re-recorded.
  ui.Picture? _meteorPictureFor(Size size) {
    final sig =
        '${size.width.toStringAsFixed(1)}x${size.height.toStringAsFixed(1)}'
        '|$_meteorPileVersion|$_meteorGlyphSig';
    if (sig == _meteorPictureSig && _meteorPicture != null) {
      return _meteorPicture;
    }
    _meteorPictureSig = sig;
    _meteorPicture?.dispose();
    _meteorPicture = null;
    if (_meteorPiled.isEmpty) return null;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder, Offset.zero & size);
    for (final p in _meteorPiled) {
      _paintMeteorGlyph(
        canvas,
        p.char,
        Offset(p.x, p.y),
        p.rot,
        p.scale,
        _kMeteorLandedAlpha,
      );
    }
    final pic = recorder.endRecording();
    _meteorPicture = pic;
    return pic;
  }

  /// The falling character painter: press character + transparency bucket to cache (used for
  /// re-recording/flying).
  TextPainter _meteorGlyphPainter(String ch, double alpha) {
    final profile = _profileForStyle(
      LyricAnimationStyle.meteor,
      _lastViewportH,
    );
    final sig =
        '${profile.fontSize}|${profile.weight}|${_playedColor.toARGB32()}';
    if (_meteorGlyphSig != sig) {
      _meteorGlyphCache.clear();
      _meteorGlyphSig = sig;
    }
    final bucket = _alphaBucket(alpha);
    final key = '$ch|$bucket';
    var tp = _meteorGlyphCache[key];
    if (tp == null) {
      tp = TextPainter(
        text: TextSpan(
          text: ch,
          style: TextStyle(
            fontSize: profile.fontSize,
            fontWeight: profile.weight,
            color: _playedColor.withValues(alpha: bucket),
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      if (_meteorGlyphCache.length > 320) _meteorGlyphCache.clear();
      _meteorGlyphCache[key] = tp;
    }
    return tp;
  }

  /// Draw a word: with the center of the word as the anchor point, it can be rotated/zoomed.
  void _paintMeteorGlyph(
    Canvas canvas,
    String ch,
    Offset center,
    double rot,
    double scale,
    double alpha,
  ) {
    final tp = _meteorGlyphPainter(ch, alpha);
    canvas.save();
    canvas.translate(center.dx, center.dy);
    if (rot != 0) canvas.rotate(rot);
    if (scale != 1.0) canvas.scale(scale, scale);
    tp.paint(canvas, Offset(-tp.width / 2, -tp.height / 2));
    canvas.restore();
  }

  /// Draw a character in flight: main displacement + lateral swing + longitudinal undulation + slow
  /// rotation, with a small meteor trail during the take-off phase (it fades away after drifting
  /// away).
  void _drawMeteorLeaf(Canvas canvas, _MeteorLeaf leaf, double fs, int nowMs) {
    final t = ((nowMs - leaf.spawnMs) / _kMeteorFallMs).clamp(0.0, 1.0);
    final ease = _easeOutCubic(t);
    // Vertical: a slightly gentle fall (the lightness of falling comes from the horizontal direction, if the vertical direction is too steep, it will look like falling rocks).
    final fall = math.pow(t, 1.18).toDouble();
    // After taking off, you are "held up" for a while (the first 16% of the trip goes up and then back down): This is the key to the word "floating".
    // If you fall straight down from the grid, you will feel like you are being pushed down, rather than floating away on your own.
    final lift = math.sin(math.pi * (t / 0.16).clamp(0.0, 1.0)) * fs * 0.30;
    final y =
        leaf.fromY +
        (leaf.toY - leaf.fromY) * fall -
        lift +
        math.sin(t * math.pi * 3.0 + leaf.bobPhase) * leaf.bobAmp * (1 - t);
    // Horizontal: main drift + swing; swing multiplied by (1-t) to converge to 0 ⇒ must fall on the stacking position.
    final x =
        leaf.fromX +
        (leaf.toX - leaf.fromX) * ease +
        math.sin(t * math.pi * 2.0 + leaf.swayPhase) * leaf.swayAmp * (1 - t);
    final rot = leaf.rotStart + leaf.rotSpan * t;
    final scale = 1.0 - 0.18 * t;

    // Trail: Only retain a little bit of the identity of a "shooting star" during the first half of takeoff, and let it become a leaf when it drifts far away.
    if (t < 0.5) {
      final fade = 1 - t / 0.5;
      final tailLen = fs * (0.45 + 0.85 * t);
      final end = Offset(x, y - tailLen);
      canvas.drawLine(
        end,
        Offset(x, y),
        Paint()
          ..strokeCap = StrokeCap.round
          ..strokeWidth = fs * 0.26
          ..color = _currentColor.withValues(alpha: 0.11 * fade),
      );
      final core =
          Color.lerp(_currentColor, Colors.white, 0.55) ?? _currentColor;
      canvas.drawLine(
        Offset(x, y - tailLen * 0.62),
        Offset(x, y),
        Paint()
          ..strokeCap = StrokeCap.round
          ..strokeWidth = fs * 0.10
          ..color = core.withValues(alpha: 0.32 * fade),
      );
    }

    _paintMeteorGlyph(canvas, leaf.char, Offset(x, y), rot, scale, 1.0);
  }

  // ── PV / ECHO Draw cache ─────────────────────────────────────────────

  /// PV fly-in style: currently playing color + glow, fade in with alpha (reveals special effects
  /// layer).
  TextStyle _pvGlyphStyle(double alpha) {
    final p = _lastProfile;
    final shadows = p.glowFar > 0
        ? <Shadow>[
            Shadow(
              color: _playedColor.withValues(alpha: 0.5),
              blurRadius: p.glowNear,
            ),
            Shadow(
              color: _playedColor.withValues(alpha: 0.3),
              blurRadius: p.glowFar,
            ),
          ]
        : null;
    return TextStyle(
      fontSize: p.fontSize,
      fontWeight: p.weight,
      color: _currentColor.withValues(alpha: alpha),
      shadows: shadows,
    );
  }

  /// Verbatim painter caching (alpha bucketing to avoid rebuilding every frame).
  TextPainter _pvGlyphPainter(String ch, {required double alpha}) {
    final bucket = _alphaBucket(alpha);
    final sig =
        '${_lastProfile.fontSize}|${_lastProfile.weight}|${_playedColor.toARGB32()}|${_currentColor.toARGB32()}';
    if (_pvGlyphSig != sig) {
      _pvGlyphCache.clear();
      _pvGlyphSig = sig;
    }
    final key = '$ch|$bucket';
    var tp = _pvGlyphCache[key];
    if (tp == null) {
      tp = TextPainter(
        text: TextSpan(text: ch, style: _pvGlyphStyle(bucket)),
        textDirection: TextDirection.ltr,
      )..layout();
      if (_pvGlyphCache.length > 400) _pvGlyphCache.clear();
      _pvGlyphCache[key] = tp;
    }
    return tp;
  }

  static double _alphaBucket(double a) {
    const buckets = [1.0, 0.8, 0.6, 0.4, 0.2, 0.1];
    for (final b in buckets) {
      if (a >= b - 0.01) return b;
    }
    return 0.1;
  }

  /// The entire line of dark painter (same font weight/size as base, ensuring alignment with the
  /// cropping boundary).
  TextPainter _pvDimPainter(String text) {
    final sig =
        '${_lastProfile.fontSize}|${_lastProfile.weight}|${_baseColor.toARGB32()}';
    if (_pvDimSig != sig) {
      _pvDimCache.clear();
      _pvDimSig = sig;
    }
    var tp = _pvDimCache[text];
    if (tp == null) {
      tp = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(
            fontSize: _lastProfile.fontSize,
            fontWeight: _lastProfile.weight,
            color: _baseColor.withValues(alpha: 0.30),
            height: _lastProfile.lineHeight,
          ),
        ),
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: math.max(1.0, _lastMaxWidth));
      _pvDimCache[text] = tp;
    }
    return tp;
  }

  _EchoPicture _echoPictureFor(
    String ch,
    double fontSize,
    Color color,
    double alpha,
  ) {
    final sizeBucket = (fontSize * 2).round() / 2;
    final alphaBucket = _alphaBucket(alpha);
    final key = '$ch|$sizeBucket|$alphaBucket';
    final sig = '${_playedColor.toARGB32()}';
    if (_echoPictureSig != sig) {
      _echoPictures.clear();
      _echoPictureSig = sig;
    }
    final cached = _echoPictures[key];
    if (cached != null) return cached;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final tp = TextPainter(
      text: TextSpan(
        text: ch,
        style: TextStyle(
          fontSize: sizeBucket,
          fontWeight: _lastProfile.weight,
          foreground: Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(1.2, sizeBucket * 0.045)
            ..color = color.withValues(alpha: 0.55 * alphaBucket),
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset.zero);
    final pic = _EchoPicture(recorder.endRecording(), tp.width, tp.height);
    if (_echoPictures.length > 64) _echoPictures.clear();
    _echoPictures[key] = pic;
    return pic;
  }

  @override
  void didUpdateWidget(covariant LyricsViewWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.position != widget.position) {
      _lastPos = widget.position;
      _lastPosWallClock = DateTime.now();
    }
    // Whether the progress has "jumped" (fast forward/rewind/click on the lyrics to jump). Adjacent frames during normal playback
    // The position difference is only tens to hundreds of milliseconds, and only seek will span more than 1s at a time.
    final jumped =
        (widget.position - oldWidget.position).inMilliseconds.abs() > 1200;
    if (oldWidget.lyrics.length != widget.lyrics.length ||
        oldWidget.lyrics != widget.lyrics ||
        oldWidget.style != widget.style) {
      _itemKeys = List.generate(widget.lyrics.length, (_) => GlobalKey());
      _timelines = _buildTimelines(widget.lyrics);
      _measureCache.clear();
      _pvPrevLine = -1;
      _pvRevealT = 1;
      _pvParticles.clear();
      _pvSparkles.clear();
      _echoFragments.clear();
      _echoLine = -1;
      _echoSpawned = 0;
      // Change song/change style: The characters in Falling and the stack at the bottom are all invalidated (the line number and font size have changed).
      _resetMeteor();
      _scrollRetries = 0;
      _mixedEnterKind = 0;
      _updateCurrentIndices();
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _scrollToCurrentLine(animate: false),
      );
    } else {
      final oldLineIndex = _currentLineIndex;
      _updateCurrentIndices();
      if (jumped) {
        // Fast forward/rewind: The falling words are launched according to the "moment after singing", and the set time after the jump
        // The entire axis fails, leaving a bunch of words floating down from the old position. Just clear the place and start again.
        _resetMeteor();
      }
      if (_currentLineIndex != oldLineIndex) {
        if (jumped) {
          // ⚠️ Fast forward/rewind must be **ignored** _isUserScrolling: The user has just manually scrolled through the lyrics
          // (Or scroll before clicking the waveform), otherwise it will be automatically centered and swallowed during the 4s silent period——
          // This is one of the root causes of "the current line does not return to the center of the screen after fast forwarding/fast rewinding".
          _isUserScrolling = false;
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => _scrollToCurrentLine(),
          );
        } else if (!_isUserScrolling) {
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => _scrollToCurrentLine(),
          );
        }
      }
    }
  }

  @override
  void dispose() {
    // ui.Picture is an engine-side resource and must be released explicitly (unlike Dart objects that can rely on GC).
    _meteorPicture?.dispose();
    _meteorPicture = null;
    _ticker.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  // ──Scroll ───────────────────────────────────────────────────────
  void _scrollToCurrentLine({bool animate = true}) {
    if (!_scrollController.hasClients) return;
    final index = _currentLineIndex;
    if (index < 0 || index >= _itemKeys.length) return;

    final viewportHeight = _scrollController.position.viewportDimension;
    final maxScrollExtent = _scrollController.position.maxScrollExtent;
    final box =
        _itemKeys[index].currentContext?.findRenderObject() as RenderBox?;

    double targetOffset;
    if (box == null) {
      // The target row has not been constructed yet (first frame, lazy loading, cross-screen fast forward/rewind). At this time **cannot** press
      // Fixed line height estimate: Actual single line in large font style (meteor/drop/cube...) is 70~100dp.
      // Pressing 56dp is estimated to be off by several hundred dp - the symptom is "the current line is not in the center of the screen after fast forwarding/fast rewinding.
      // It’s not even visible at all.” Here, the actual layout height of each line is accumulated to directly calculate the precise offset.
      targetOffset = _offsetForUnbuiltLine(index, viewportHeight);
      // Long-distance jumps will land directly without any long-distance animation: sliding for a while and then correcting will make it more wobbly.
      _scrollController.jumpTo(targetOffset.clamp(0.0, maxScrollExtent));
      // After placement, the target row has entered the construction range. Calibrate again (use it when you get the real RenderBox
      // The measured coordinates are closed to avoid boundary deviation caused by underestimation of maxScrollExtent).
      if (_scrollRetries < 2) {
        _scrollRetries++;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _scrollToCurrentLine(animate: false);
        });
      }
      return;
    }
    _scrollRetries = 0;

    final listBox =
        _scrollController.position.context.storageContext.findRenderObject()
            as RenderBox?;
    if (listBox == null) return;

    final itemOffset = box.localToGlobal(Offset.zero, ancestor: listBox).dy;
    final itemHeight = box.size.height;
    targetOffset =
        _scrollController.offset +
        itemOffset -
        (viewportHeight / 2) +
        (itemHeight / 2);
    final clampedOffset = targetOffset.clamp(0.0, maxScrollExtent);

    if (!animate) {
      _scrollController.jumpTo(clampedOffset);
      return;
    }
    _scrollController.animateTo(
      clampedOffset,
      duration: const Duration(milliseconds: 520),
      curve: const _SpringCurve(),
    );
  }

  /// When the target row has not yet been constructed, its vertical offset: **Accumulate the true
  /// typesetting height row by row**.
  ///
  /// See [_buildLineItem] for the list structure: `Padding(vertical: current row 12 / other rows rowGap) >
  /// CustomPaint(measured.base.height + 6)`; the top space is equal to `viewportHeight * 0.4` in
  /// build. The row height only depends on the text and font size (the color does not affect it).
  /// The measurement results share [_measureCache] with the item construction. Once the row is
  /// constructed, it will directly hit the cache.
  double _offsetForUnbuiltLine(int index, double viewportHeight) {
    final maxWidth = _lastMaxWidth;
    // Top Padding = topPadding(viewportHeight * 0.4) in build().
    var y = (_lastViewportH > 0 ? _lastViewportH : viewportHeight) * 0.4;
    for (var i = 0; i < index; i++) {
      y += _lineItemHeight(i, maxWidth);
    }
    return y + _lineItemHeight(index, maxWidth) / 2 - viewportHeight / 2;
  }

  /// The actual typesetting height of line [i] (including upper and lower padding), used for
  /// accurate positioning when not constructed.
  double _lineItemHeight(int i, double maxWidth) {
    final profile = _profileForLine(i);
    final pad = i == _currentLineIndex ? 12.0 : profile.rowGap;
    final timeline = i < _timelines.length ? _timelines[i] : null;
    double contentHeight;
    if (timeline == null || timeline.isEmpty) {
      // Highly consistent with _buildFallbackText's Text (single line '♪').
      contentHeight = profile.fontSize * profile.lineHeight;
    } else {
      // Take the exact same measurement entrance as the item construction, so that the row height can be consistent with the real layout pixel by pixel.
      // (The cache is verified internally by text + style signature, and the old height will not be used when changing styles/font sizes).
      final measured = _measureFor(
        i,
        maxWidth,
        timeline,
        profile,
        _styleForLine(i),
      );
      contentHeight = measured.base.height + 6;
    }
    return contentHeight + pad * 2;
  }

  // ── Style and layout ───────────────────────────────────────────────────

  /// Analyze visual parameters according to style and viewport height (PV's giant characters adapt
  /// to the viewport).
  _StyleProfile _profileFor(double viewportHeight) =>
      _profileForStyle(widget.style, viewportHeight);

  _StyleProfile _profileForStyle(
    LyricAnimationStyle style,
    double viewportHeight,
  ) {
    switch (style) {
      case LyricAnimationStyle.typewriter:
        // Typewriter: type out word by word + flashing cursor on the right side of the current word, no glow, no scaling of the current word,
        // It is clearly distinguished from the classic (without glow but amplified by the current character) in its movement form.
        return const _StyleProfile(
          fontSize: 21.0,
          lineHeight: 1.42,
          glowNear: 0.0,
          glowFar: 0.0,
          rowGap: 8.0,
          charZoom: 1.0,
          typewriter: true,
        );
      case LyricAnimationStyle.meteor:
        // Meteor Falling: The font size is the same as drop, and the line spacing is wider - the sung words should have a trail
        // Flying down, if there is no margin between the lines, the meteor will directly hit the next line of lyrics.
        return const _StyleProfile(
          fontSize: 25.0,
          lineHeight: 1.40,
          glowNear: 10.0,
          glowFar: 26.0,
          rowGap: 18.0,
          weight: FontWeight.w700,
          charZoom: 1.0,
        );
      case LyricAnimationStyle.pv:
        // Text PV: Single line giant text + spacing, flying in/out animation in this file _PvPainter.
        final size = (viewportHeight / 11).clamp(30.0, 42.0);
        return _StyleProfile(
          fontSize: size,
          lineHeight: 1.24,
          glowNear: 12.0,
          glowFar: 30.0,
          rowGap: 16.0,
          weight: FontWeight.w800,
        );
      case LyricAnimationStyle.echo:
        return const _StyleProfile(
          fontSize: 21.0,
          lineHeight: 1.42,
          glowNear: 0.0,
          glowFar: 0.0,
          rowGap: 10.0,
          charZoom: 1.14,
        );
      case LyricAnimationStyle.drop:
        // Gravity Fall: The font size is the same as the PV, and the line spacing is relaxed to leave space for the falling trajectory and landing point halo.
        return const _StyleProfile(
          fontSize: 25.5,
          lineHeight: 1.42,
          glowNear: 10.0,
          glowFar: 26.0,
          rowGap: 14.0,
          weight: FontWeight.w700,
          charZoom: 1.10,
        );
      case LyricAnimationStyle.burst:
        // Left and right ejection: thickest + strong glow, only horizontal smear and radiation can be seen clearly.
        return const _StyleProfile(
          fontSize: 25.0,
          lineHeight: 1.38,
          glowNear: 10.0,
          glowFar: 28.0,
          rowGap: 14.0,
          weight: FontWeight.w700,
          charZoom: 1.12,
        );
      case LyricAnimationStyle.cube:
        // Three-dimensional screw-in: extra thick + strongest glow (the text will darken when turned to the side and needs to be supported by a backlight).
        return const _StyleProfile(
          fontSize: 25.5,
          lineHeight: 1.40,
          glowNear: 12.0,
          glowFar: 30.0,
          rowGap: 14.0,
          weight: FontWeight.w800,
          charZoom: 1.10,
        );
      case LyricAnimationStyle.punch:
        // Impact word explosion: The zoom is done by the drawing layer itself (2.4 times the zoom), here charZoom is set to 1
        // Avoid overlapping with word blast zoom.
        return const _StyleProfile(
          fontSize: 25.0,
          lineHeight: 1.40,
          glowNear: 12.0,
          glowFar: 32.0,
          rowGap: 14.0,
          weight: FontWeight.w800,
          charZoom: 1.0,
        );
      case LyricAnimationStyle.wave:
        // Water wave reflection: widen the line spacing to leave space for the mirror reflection below.
        return const _StyleProfile(
          fontSize: 25.0,
          lineHeight: 1.44,
          glowNear: 10.0,
          glowFar: 26.0,
          rowGap: 16.0,
          weight: FontWeight.w600,
          charZoom: 1.10,
        );
      case LyricAnimationStyle.classic:
        // Classic sweep: no glow, relying on "playing the current word/enlarging the entire current line" to create a sense of presence.
        return const _StyleProfile(
          fontSize: 21.0,
          lineHeight: 1.42,
          glowNear: 0.0,
          glowFar: 0.0,
          rowGap: 8.0,
          charZoom: 1.30,
        );
      case LyricAnimationStyle.mixed:
        // The typesetting of the mixed mode itself: only as a cover for "index out of bounds / plan not yet generated"
        // (During normal rendering, each sentence will be parsed into a specific style in the pool, see
        // _styleForLine). Medium size + light glow + gentle bounce, in several styles
        // At the intersection of styles, there will be no gaps when cutting styles.
        return const _StyleProfile(
          fontSize: 20.0,
          lineHeight: 1.40,
          glowNear: 8.0,
          glowFar: 20.0,
          rowGap: 10.0,
          charZoom: 1.22,
        );
    }
  }

  // ──Three colors of lyrics (the settings page can be customized; null = use the default color) ───────────────────────
  Color? get _unplayedOverride => PreferencesService.getLyricColorUnplayed();
  Color? get _currentOverride => PreferencesService.getLyricColorCurrent();
  Color? get _playedOverride => PreferencesService.getLyricColorPlayed();

  /// Not played (lyrics not sung), the default is white.
  Color get _baseColor => _unplayedOverride ?? kLyricColorUnplayedDefault;

  /// Played (lyrics that have been sung), green by default.
  Color get _playedColor => _playedOverride ?? kLyricColorPlayedDefault;

  /// Currently playing (the word being sung), the default is yellow-green.
  Color get _currentColor => _currentOverride ?? kLyricColorCurrentDefault;

  TextStyle _baseTextStyle(_StyleProfile p) => TextStyle(
    fontSize: p.fontSize,
    fontWeight: p.weight,
    color: _baseColor,
    height: p.lineHeight,
  );

  /// Highlight style: The glow style uses double-layer shadows to simulate folia's near/far
  /// BlurFilter (Shadow is Skia's native text glow, with zero additional overhead; it is only drawn
  /// in the cropping area).
  TextStyle _highlightTextStyle(_StyleProfile p) {
    final shadows = p.glowFar > 0
        ? <Shadow>[
            Shadow(
              color: _playedColor.withValues(alpha: 0.45),
              blurRadius: p.glowNear,
            ),
            Shadow(
              color: _playedColor.withValues(alpha: 0.28),
              blurRadius: p.glowFar,
            ),
          ]
        : null;
    return TextStyle(
      fontSize: p.fontSize,
      fontWeight: p.weight,
      color: _playedColor,
      height: p.lineHeight,
      shadows: shadows,
    );
  }

  /// Current character style (the character that is played and enlarged): "currently playing" color
  /// + glow consistent with the highlight.
  TextStyle _currentTextStyle(_StyleProfile p) {
    final shadows = p.glowFar > 0
        ? <Shadow>[
            Shadow(
              color: _currentColor.withValues(alpha: 0.5),
              blurRadius: p.glowNear,
            ),
            Shadow(
              color: _currentColor.withValues(alpha: 0.3),
              blurRadius: p.glowFar,
            ),
          ]
        : null;
    return TextStyle(
      fontSize: p.fontSize,
      fontWeight: p.weight,
      color: _currentColor,
      height: p.lineHeight,
      shadows: shadows,
    );
  }

  _MeasuredLine _measureFor(
    int i,
    double maxWidth,
    LyricLineTimeline timeline,
    _StyleProfile profile,
    LyricAnimationStyle style,
  ) {
    if ((maxWidth - _measureMaxWidth).abs() > 0.5) {
      _measureCache.clear();
      _measureMaxWidth = maxWidth;
    }
    final colorSig =
        '${_baseColor.toARGB32()}-${_playedColor.toARGB32()}-${_currentColor.toARGB32()}-${style.name}-${profile.fontSize}-${profile.weight}';
    final cached = _measureCache[i];
    if (cached != null &&
        cached.text == timeline.text &&
        cached.colorSig == colorSig) {
      return cached;
    }
    final measured = _measureLine(timeline, maxWidth, colorSig, profile);
    _measureCache[i] = measured;
    return measured;
  }

  _MeasuredLine _measureLine(
    LyricLineTimeline timeline,
    double maxWidth,
    String colorSig,
    _StyleProfile profile,
  ) {
    final base = TextPainter(
      text: TextSpan(text: timeline.text, style: _baseTextStyle(profile)),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: math.max(1.0, maxWidth));
    final highlight = TextPainter(
      text: TextSpan(text: timeline.text, style: _highlightTextStyle(profile)),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: math.max(1.0, maxWidth));

    final metrics = base.computeLineMetrics();
    // This SDK has no LineMetrics top/bottom, and uses height to cumulatively derive the upper and lower boundaries of each visual line.
    final lineTops = <double>[];
    final lineBottoms = <double>[];
    double acc = 0;
    for (final m in metrics) {
      lineTops.add(acc);
      acc += m.height;
      lineBottoms.add(acc);
    }

    final offsets = timeline.utf16BoundaryOffsets;
    final boundaries = <_Boundary>[];
    double lastX = 0;
    var lastLine = 0;
    for (var i = 0; i < offsets.length; i++) {
      final off = offsets[i];
      if (i + 1 < offsets.length) {
        // i-th word: must use **non-zero-width** selection - this SDK is zero-width
        // selection returns an empty box list (so that boundaries are all (0,0): the current word
        // Zoom in and draw to the beginning of the sentence, swipe to highlight is invalid, PV/ECHO special effects are all in the wrong position).
        final boxes = base.getBoxesForSelection(
          TextSelection(baseOffset: off, extentOffset: offsets[i + 1]),
        );
        if (boxes.isNotEmpty) {
          lastX = boxes.first.left;
          lastLine = _lineIndexForTop(boxes.first.top, lineTops);
        }
      } else if (off > 0) {
        // Sentinel at the end: Take the right edge of the last word box for "singing the whole line" to determine if it is full.
        final boxes = base.getBoxesForSelection(
          TextSelection(baseOffset: offsets[i - 1], extentOffset: off),
        );
        if (boxes.isNotEmpty) {
          lastX = boxes.last.right;
          lastLine = _lineIndexForTop(boxes.last.top, lineTops);
        }
      }
      boundaries.add(_Boundary(lastX, lastLine));
    }

    // classic+sentence-by-sentence (no word-level timeline): additionally lay out an entire line of painter in the "currently playing" color,
    // For row-level three-state coloring (the entire current row = current color, user settings take effect). Verbatim lines are not required
    // (The current color is borne by the current word play), and other styles are not required.
    // Cache safety: This branch only depends on (style, this line hasWordTimestamps), and style or lyrics
    // _measureCache will be cleared for any changes, and there is no dirty cache of "same signature but missing painter".
    TextPainter? lineCurrentPainter;
    if (widget.style == LyricAnimationStyle.classic &&
        !timeline.hasWordTimestamps) {
      lineCurrentPainter = TextPainter(
        text: TextSpan(text: timeline.text, style: _currentTextStyle(profile)),
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: math.max(1.0, maxWidth));
    }

    return _MeasuredLine(
      text: timeline.text,
      colorSig: colorSig,
      base: base,
      highlight: highlight,
      currentLine: lineCurrentPainter,
      metrics: metrics,
      lineTops: lineTops,
      lineBottoms: lineBottoms,
      boundaries: boundaries,
      // paragraph shrink-to-fit: The actual width of the text is ≤ maxWidth, and the center offset is filled.
      originX: math.max(0.0, (maxWidth - base.width) / 2),
    );
  }

  /// The row number to which a given y belongs is deduced from the visual row accumulation top.
  int _lineIndexForTop(double top, List<double> lineTops) {
    var idx = 0;
    for (var l = 0; l < lineTops.length; l++) {
      if (lineTops[l] <= top + 0.5) {
        idx = l;
      } else {
        break;
      }
    }
    return idx;
  }

  // ──Construction───────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    if (widget.style == LyricAnimationStyle.pv) {
      // PV uses an independent canvas and has no falling layer; the switch must also be turned off here, otherwise it will be cut from Meteor to
      // It will remain true during PV (the inline painter and the falling layer must be both on and off).
      _meteorEscapes = false;
      return _buildPvView();
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = math.max(1.0, constraints.maxWidth - _kHPadding * 2);
        final viewportHeight = constraints.maxHeight;
        // Blend Mode: Frame forward first to make sure the sentence-by-sentence style plan is in place (each line gets its own font size/glow accordingly).
        _ensureMixedPlan();
        final profile = _profileFor(viewportHeight);
        _lastMaxWidth = maxWidth;
        _lastProfile = profile;
        _lastViewportH = viewportHeight;
        _lastViewportW = constraints.maxWidth;
        // Whether the viewport is high enough determines "whether the finished words will stay in the line and fall for a while, or float to the bottom of the screen."
        // The inline renderer and the falling layer share this switch and must be turned on and off at the same time.
        _meteorEscapes =
            _meteorOverlayNeeded && viewportHeight >= _kMeteorMinViewport;

        // Mixed mode: text PV stage - only the current sentence is displayed (played/to-be-played are not rendered at all),
        // The entire sentence is centered, and each sentence has random entry animation and random visual style. You can scroll the entire column without moving.
        if (widget.style == LyricAnimationStyle.mixed) {
          return _buildMixedStage(constraints, maxWidth, viewportHeight);
        }

        final topPadding = viewportHeight * 0.4;
        final bottomPadding = viewportHeight * 0.4;

        final list = NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            if (notification is UserScrollNotification) {
              _isUserScrolling = true;
              Future.delayed(const Duration(seconds: 4), () {
                if (mounted) _isUserScrolling = false;
              });
            }
            return false;
          },
          child: ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (rect) => const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.transparent,
                Colors.black,
                Colors.black,
                Colors.transparent,
              ],
              stops: [0.0, 0.10, 0.90, 1.0],
            ).createShader(rect),
            child: ListView.builder(
              controller: _scrollController,
              padding: EdgeInsets.only(
                top: topPadding,
                bottom: bottomPadding,
                left: _kHPadding,
                right: _kHPadding,
              ),
              itemCount: widget.lyrics.length,
              itemBuilder: (context, index) => _buildLineItem(index, maxWidth),
            ),
          ),
        );

        // The special effects layer is always laid on the upper layer of the lyrics list (covering the lyrics, not being covered by the lyrics),
        // And it must be outside the ShaderMask of the list - that layer of gradient fades the upper and lower 10% to transparent,
        // The characters floating to the bottom of the screen will be eaten together.
        // The blending mode has already taken the single sentence stage and comes with its own special effects layer, and it will not go here.
        final overlays = <Widget>[];
        if (widget.style == LyricAnimationStyle.echo) {
          overlays.add(
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(painter: _EchoPainter(this)),
              ),
            ),
          );
        }
        if (_meteorEscapes) {
          overlays.add(
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(painter: _MeteorLayerPainter(this)),
              ),
            ),
          );
        }
        if (overlays.isEmpty) return list;
        return Stack(children: <Widget>[list, ...overlays]);
      },
    );
  }

  /// PV canvas view: replace the entire list, single line giant text + fly in + collapse
  /// disintegration + flash point.
  Widget _buildPvView() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = math.max(1.0, constraints.maxWidth - _kHPadding * 2);
        final profile = _profileFor(constraints.maxHeight);
        _lastMaxWidth = maxWidth;
        _lastProfile = profile;
        _lastViewportH = constraints.maxHeight;
        return ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (rect) => const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Colors.transparent,
              Colors.black,
              Colors.black,
              Colors.transparent,
            ],
            stops: [0.0, 0.08, 0.92, 1.0],
          ).createShader(rect),
          child: CustomPaint(size: Size.infinite, painter: _PvPainter(this)),
        );
      },
    );
  }

  /// Mixed mode single sentence stage: only the current playing sentence is drawn in the entire
  /// column (the played/to-be played sentences are not rendered).
  ///
  /// When the current sentence is drawn in different styles, it takes different presentation channels:
  /// - **PV**: Directly lay out [_PvPainter]'s "entire sentence center" canvas, completely retaining the word-by-word fly-in reveal,
  /// Dark background cutting, breathing, cloud chamber trails and four-point flash points of singing words (the same as selecting "Text PV" separately);
  /// - **Other styles**: Centered items (word-by-word animation is handled by [_MotionLinePainter]),
  /// Use random entry animation to connect when changing lines.
  Widget _buildMixedStage(
    BoxConstraints constraints,
    double maxWidth,
    double viewportHeight,
  ) {
    _lastMaxWidth = maxWidth;
    _lastViewportH = viewportHeight;
    final idx = _currentLineIndex;
    final lineStyle = _styleForLine(idx);
    if (idx >= 0 && idx < widget.lyrics.length) {
      _lastProfile = _profileForLine(idx);
    }

    final Widget body;
    if (idx < 0 || idx >= widget.lyrics.length) {
      body = const SizedBox.shrink();
    } else if (lineStyle == LyricAnimationStyle.pv) {
      // ⚠️ An extra layer is deliberately added here: in earlier versions of the mixed stage, all mixed stages were rendered using list entries, and PV sentences could only be
      // Get "Sweep + Fragments", fly into/reveal/track without running away, the "text PV" that the user sees
      // "Not present" is how it comes about. Now that you have drawn a PV, replace the whole piece with a PV canvas.
      body = Positioned.fill(
        child: CustomPaint(size: Size.infinite, painter: _PvPainter(this)),
      );
    } else {
      body = Center(
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 320),
          switchInCurve: Curves.easeOutCubic,
          transitionBuilder: _mixedEnterTransition,
          child: KeyedSubtree(
            key: ValueKey<int>(idx),
            child: _buildLineItem(idx, maxWidth),
          ),
        ),
      );
    }

    return Stack(
      children: [
        body,
        // Special effects layer: ECHO The drifting debris serves as the background, and the PV cloud chamber tracks and four-pointed flash points of the singing words are pressed on the upper layer.
        // The PV sentence will actively skip the PV part (the canvas has been drawn once to avoid double strokes).
        Positioned.fill(
          child: IgnorePointer(
            child: CustomPaint(painter: _MixedFxPainter(this)),
          ),
        ),
        // Falling Meteor: The sentences that draw meteors in the mixed mode also float the words to the bottom of the screen and stack them.
        // (The emission criterion is "the style of the current sentence == meteor", see _updateMeteor).
        if (_meteorEscapes)
          Positioned.fill(
            child: IgnorePointer(
              child: CustomPaint(painter: _MeteorLayerPainter(this)),
            ),
          ),
      ],
    );
  }

  /// Mixed mode sentence-by-sentence random entry animation: 0 fade in and move up / 1 zoom in / 2
  /// slide in right.
  Widget _mixedEnterTransition(Widget child, Animation<double> anim) {
    switch (_mixedEnterKind) {
      case 1:
        return FadeTransition(
          opacity: anim,
          child: ScaleTransition(
            scale: Tween(begin: 0.86, end: 1.0).animate(anim),
            child: child,
          ),
        );
      case 2:
        return FadeTransition(
          opacity: anim,
          child: SlideTransition(
            position: Tween(
              begin: const Offset(0.25, 0),
              end: Offset.zero,
            ).animate(anim),
            child: child,
          ),
        );
      default:
        return FadeTransition(
          opacity: anim,
          child: SlideTransition(
            position: Tween(
              begin: const Offset(0, 0.10),
              end: Offset.zero,
            ).animate(anim),
            child: child,
          ),
        );
    }
  }

  static const Duration _toneDuration = Duration(milliseconds: 260);

  /// Construct the [index] lyrics. In mixed mode, each sentence is parsed into its own style (font
  /// size/glow/weight/line spacing) as planned, so the typesetting parameters of this index ray are
  /// independent sentence by sentence.
  Widget _buildLineItem(int index, double maxWidth) {
    final line = widget.lyrics[index];
    final lineStyle = _styleForLine(index);
    final profile = _profileForLine(index);
    final timeline = (index >= 0 && index < _timelines.length)
        ? _timelines[index]
        : null;
    final isActive = index == _currentLineIndex;
    final dist = _currentLineIndex < 0 ? index + 1 : index - _currentLineIndex;
    final absDist = dist.abs();

    // The current line no longer amplifies the entire line: the timeline is evenly divided so that all lyrics (including ordinary LRC) support verbatim.
    // Presence is provided by _SweepPainter's "Current Word Play"; the line itself remains at 1.0.
    final scale = isActive ? 1.0 : math.max(0.80, 1.0 - 0.07 * absDist);
    double alpha;
    if (isActive) {
      alpha = 1.0;
    } else if (dist < 0) {
      alpha = math.max(0.34, 0.55 - 0.06 * (absDist - 1)); // Sung: Darker
    } else {
      alpha = math.max(0.40, 0.66 - 0.08 * (absDist - 1)); // Not sung: slightly brighter
    }

    final Widget content;
    if (timeline == null || timeline.isEmpty) {
      content = _buildFallbackText(line, isActive, profile);
    } else {
      final measured = _measureFor(
        index,
        maxWidth,
        timeline,
        profile,
        lineStyle,
      );
      final position = _interpolatedPosition();
      // Take the currently sung word and give it to the renderer for playback and amplification:
      // Lyrics with word timestamps use the real verbatim time; ordinary LRC uses the evenly divided timeline, also verbatim.
      //
      // classic (classic sweep) diversion fix: lines only have sentence-by-sentence timeline (no real WordTiming)
      // Scan through the sentences sentence by sentence (the filling layer changes the color of the entire sentence), and no longer do "equal time = false word by word"
      // The current word is played; only lines with a real word-level timeline (A2 Enhanced LRC) are played word by word.
      // The rest of the styles keep the original behavior - the sentences with classic drawn inside mixed also remain unchanged.
      // (Press widget.style instead of lineStyle to determine, to avoid accidentally damaging the mixed mode).
      final classicFakeWordLine =
          widget.style == LyricAnimationStyle.classic &&
          !timeline.hasWordTimestamps;
      // classic + sentence-by-sentence line-level three-state coloring: the entire sentence filling of the filling layer only recognizes the "played" color, currently
      // Can't get the "currently playing" color. Directly specify the color of the entire row by row status - current row = currently playing
      // Color (user setting takes effect), played line = played color, unplayed line = null (keep unplayed color).
      // When playback advances, it switches sentence by sentence with _currentLineIndex; verbatim (A2) lines are not affected.
      TextPainter? lineStatePainter;
      if (classicFakeWordLine) {
        if (isActive) {
          lineStatePainter = measured.currentLine ?? measured.highlight;
        } else if (dist < 0) {
          lineStatePainter = measured.highlight;
        }
      }
      var charZoom = 1.0;
      TextPainter? zoomGlyph;
      if (isActive &&
          profile.charZoom > 1.0 &&
          !classicFakeWordLine) {
        final fill = graphemeFillAt(timeline, position);
        if (fill.index >= 0 && fill.index < timeline.graphemes.length) {
          charZoom = profile.charZoom;
          zoomGlyph = _zoomGlyphPainter(
            timeline.graphemes[fill.index].char,
            profile,
          );
        }
      }
      content = CustomPaint(
        size: Size(maxWidth, measured.base.height + 6),
        // Verbatim redraw styles (meteor/drop/burst/cube/punch/wave) are taken over by this layer:
        // They also have their own font size language and word-by-word animation on top of "sweep", which only applies to the entire line.
        // Transform does not see the difference (see _MotionLinePainter annotation).
        // Only enabled for the current sentence - drawing word by word is more expensive than cropping the entire line, and filling the entire screen will drop frames.
        painter: isActive && _isMotionStyle(lineStyle)
            ? _MotionLinePainter(
                measured: measured,
                profile: profile,
                style: lineStyle,
                timeline: timeline,
                position: position,
                clock: _pvClock,
                baseColor: _baseColor,
                playedColor: _playedColor,
                currentColor: _currentColor,
                glyphs: _motionGlyphs,
                charZoom: profile.charZoom,
                // When the viewport is high enough, the finished words are handed over to the falling layer covering the viewport (floating all the way to the screen
                // bottom and stacked), leaving only traces in the row; the short viewport fell down and burned out in the row.
                meteorEscapes: _meteorEscapes,
                meteorEscapeMs:
                    _meteorEscapes && lineStyle == LyricAnimationStyle.meteor
                    ? _escapeMsFor(index)
                    : null,
              )
            : _SweepPainter(
                base: measured.base,
                highlight: measured.highlight,
                metrics: measured.metrics,
                lineTops: measured.lineTops,
                lineBottoms: measured.lineBottoms,
                boundaries: measured.boundaries,
                timeline: timeline,
                position: position,
                charZoom: charZoom,
                zoomGlyph: zoomGlyph,
                originX: measured.originX,
                typewriter: profile.typewriter,
                cursorColor: _currentColor,
                lineStatePainter: lineStatePainter,
              ),
      );
    }

    return GestureDetector(
      key: _itemKeys[index],
      onTap: () {
        if (widget.onSeek != null) {
          widget.onSeek!(line.timestamp);
          setState(() => _isUserScrolling = false);
        }
      },
      child: AnimatedScale(
        scale: scale,
        duration: _toneDuration,
        curve: Curves.easeOutCubic,
        child: AnimatedOpacity(
          opacity: alpha,
          duration: _toneDuration,
          child: Padding(
            padding: EdgeInsets.symmetric(
              vertical: isActive ? 12 : profile.rowGap,
            ),
            // All animation effects are completed literally by the drawing layer (see _MotionLinePainter); the outer layer is no longer
            // Set the whole sentence Transform - that will fight with the verbatim phase, and was also "Five styles look
            // "Almost the same" root cause.
            child: content,
          ),
        ),
      ),
    );
  }

  Widget _buildFallbackText(
    LyricLine line,
    bool isActive,
    _StyleProfile profile,
  ) {
    return Text(
      line.text.isEmpty ? '♪' : line.text,
      textAlign: TextAlign.center,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: profile.fontSize,
        fontWeight: profile.weight,
        color: isActive ? _currentColor : _baseColor,
        height: profile.lineHeight,
      ),
    );
  }
}

/// The fade-in coefficient (0..1) for discoloring the entire sentence.
///
/// Ordinary LRC (without verbatim timestamp) the whole sentence changes color together: cross-fade
/// in about 90ms from the beginning of the line to avoid hard jumps; lyrics with verbatim
/// timestamps transition naturally according to word progress, and always return to 1.
double _lineColorRamp(LyricLineTimeline timeline, Duration position) {
  if (timeline.hasWordTimestamps) return 1;
  final startMs = timeline.lineStart.inMilliseconds;
  final endMs = timeline.lineEnd.inMilliseconds;
  if (endMs <= startMs) return 1;
  final span = endMs - startMs;
  final t = ((position.inMilliseconds - startMs) / span).clamp(0.0, 1.0);
  return (t / 0.05).clamp(0.0, 1.0);
}

/// Sweep the painter word by word: start by painting the whole line with a neutral color, then crop
/// the "sung part" into an accent color.
class _SweepPainter extends CustomPainter {
  final TextPainter base;
  final TextPainter highlight;
  final List<ui.LineMetrics> metrics;
  final List<double> lineTops;
  final List<double> lineBottoms;
  final List<_Boundary> boundaries;
  final LyricLineTimeline timeline;
  final Duration position;

  /// The magnification factor of the current word (draw the enlarged current word when >1 and
  /// [zoomGlyph] is not empty).
  final double charZoom;

  /// The word painter of the current word (highlight style, original font size).
  final TextPainter? zoomGlyph;

  /// Text left edge offset (centering compensation for paragraph shrink-to-fit), the difference
  /// between the x of [boundaries] and the drawing coordinate.
  final double originX;

  /// Typewriter mode: Draw a cursor vertical line on the right edge of the current word.
  final bool typewriter;

  /// Cursor color (typewriter mode); when null, fallback to the current playback color is passed in
  /// by the caller.
  final Color? cursorColor;

  /// Line-level three-state coloring (classic+sentence-by-sentence only): When it is not empty, the
  /// entire line is directly colored with the painter (current line = "currently playing" color
  /// painter, played line = "played" color painter), no more word-by-word filling and cropping -
  /// when there is no word-level timeline, the whole sentence filling only recognizes the "played"
  /// color, and the current line cannot get the "currently playing" color. null = Not played or not
  /// the scene, keep the original filling logic (unplayed fill.index < 0, only base is drawn, the
  /// results of the two paths are consistent).
  final TextPainter? lineStatePainter;

  const _SweepPainter({
    required this.base,
    required this.highlight,
    required this.metrics,
    required this.lineTops,
    required this.lineBottoms,
    required this.boundaries,
    required this.timeline,
    required this.position,
    this.charZoom = 1.0,
    this.zoomGlyph,
    this.originX = 0,
    this.typewriter = false,
    this.cursorColor,
    this.lineStatePainter,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (timeline.isEmpty) return;
    final dy = math.max(0.0, (size.height - base.height) / 2);

    // 0) Row-level three-state coloring (classic+sentence-by-sentence): The color-changing presentation of the entire sentence is retained, and the color is taken according to the row status.
    // The position of the broadcast line is far beyond the end of the line → ramp constant 1 direct drawing; do it within ~90ms from the beginning of the current line
    // Crossfade (base + alpha layer) to avoid hard jumps at line breaks.
    final linePainter = lineStatePainter;
    if (linePainter != null) {
      final ramp = _lineColorRamp(timeline, position);
      if (ramp >= 1) {
        linePainter.paint(canvas, Offset(originX, dy));
        return;
      }
      base.paint(canvas, Offset(originX, dy));
      canvas.save();
      canvas.saveLayer(
        Rect.fromLTWH(0, 0, size.width, size.height),
        Paint()..color = Colors.white.withValues(alpha: ramp),
      );
      linePainter.paint(canvas, Offset(originX, dy));
      canvas.restore();
      return;
    }

    // 1) The entire row of neutral colors (the unsung part)
    base.paint(canvas, Offset(originX, dy));

    // 2) Crop the sung part into accent color
    final fill = graphemeFillAt(timeline, position);
    final path = _buildFillPath(fill);
    if (path != null) {
      canvas.save();
      canvas.translate(0, dy);
      canvas.clipPath(path);
      final ramp = _lineColorRamp(timeline, position);
      if (ramp >= 1) {
        highlight.paint(canvas, Offset(originX, 0));
      } else {
        // The whole sentence changes color and fades in: use a layer with alpha to do a cross-fade (draw straight after the fade-in ends).
        canvas.saveLayer(
          Rect.fromLTWH(0, 0, size.width, size.height),
          Paint()..color = Colors.white.withValues(alpha: ramp),
        );
        highlight.paint(canvas, Offset(originX, 0));
        canvas.restore();
      }
      canvas.restore();
    }

    // 3) Play and amplify the current word (word-by-word lyrics): Play the sung word in sin according to the progress within the word——
    // The brightest and largest character, the first and last characters are 1.0, and there is no scaling or cutting when changing characters.
    // The position is strictly locked to the center of the word (originX + the midpoint of the word boundary) and does not drift with the line width.
    if (charZoom > 1.0 && zoomGlyph != null) {
      final glyph = zoomGlyph!; // Fields do not enjoy type promotion, take local variables
      final gi = fill.index;
      if (gi >= 0 && gi + 1 < boundaries.length) {
        final b = boundaries[gi];
        // The right edge of the last word in the line is taken from the right edge of the visual line (see _glyphRightX), otherwise it is wrapped to the first line
        // The rightmost current character will be drawn at the beginning of the progression.
        final cx = originX + _glyphCenterX(boundaries, metrics, gi);
        final cy =
            lineTops[b.line] + (lineBottoms[b.line] - lineTops[b.line]) / 2;
        final k = math.sin(math.pi * fill.fraction.clamp(0.0, 1.0));
        final z = 1.0 + (charZoom - 1.0) * k;
        canvas.save();
        canvas.translate(0, dy);
        canvas.translate(cx, cy);
        canvas.scale(z);
        canvas.translate(-cx, -cy);
        glyph.paint(
          canvas,
          Offset(cx - glyph.width / 2, cy - glyph.height / 2),
        );
        canvas.restore();
      }
    }

    // 4) Typewriter cursor: a vertical line on the right edge of the current word, advancing with the sung word (no glow, no scaling).
    if (typewriter && fill.index >= 0 && fill.index < boundaries.length) {
      final bl = boundaries[fill.index].line;
      final cx = originX + _glyphRightX(boundaries, metrics, fill.index);
      final top = dy + lineTops[bl];
      final bottom = dy + lineBottoms[bl];
      final cursor = cursorColor ?? const Color(0xFFFFFFFF);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(cx + 2, top + 1, 2.2, bottom - top - 2),
          const Radius.circular(1.1),
        ),
        Paint()..color = cursor.withValues(alpha: 0.9),
      );
    }
  }

  /// Constructs a clipping path based on the fill position.
  ///
  /// - With verbatim timestamp: verbatim sweep - the visual line before the padding line is filled in, and the padding line is filled to [x];
  /// - Normal LRC (equally divided timeline): **The whole sentence changes color together** (the entire line is filled when the current line starts),
  /// This avoids the sense of dislocation caused by the mismatch between the equalized time and the real singing; the word-by-word playing animation is not affected.
  Path? _buildFillPath(({int index, double fraction}) fill) {
    final total = timeline.graphemes.length;
    // Index == -1 means it has not started yet; index == 0 means the first word is being sung.
    // It needs to be filled in from the beginning of the line according to the progress of the characters (otherwise the first character will light up instantly and the whole character will not scan smoothly).
    if (fill.index < 0 || boundaries.isEmpty) return null;

    if (!timeline.hasWordTimestamps) {
      // The entire sentence changes color: all visual lines in this line are filled in at once.
      final path = Path();
      for (var l = 0; l < metrics.length; l++) {
        final m = metrics[l];
        path.addRect(
          Rect.fromLTRB(
            originX + m.left,
            lineTops[l],
            originX + m.left + m.width,
            lineBottoms[l],
          ),
        );
      }
      return path;
    }

    final full = fill.index >= total || fill.index >= boundaries.length - 1;
    final fillLine = full ? metrics.length : boundaries[fill.index].line;

    final path = Path();
    for (var l = 0; l < metrics.length; l++) {
      final m = metrics[l];
      final left = originX + m.left;
      final right = originX + m.left + m.width;
      final top = lineTops[l];
      final bottom = lineBottoms[l];
      if (l < fillLine) {
        path.addRect(Rect.fromLTRB(left, top, right, bottom));
      } else if (l == fillLine && !full) {
        final x0 = originX + boundaries[fill.index].x;
        // The right edge of the word at the end of the line is taken from the right edge of the visual line: the next boundary belongs to the next visual line.
        // Its x is the beginning of the next line (which will cause the sweep to go backwards when the end point is reached, and the word will never be filled).
        final x1 = originX + _glyphRightX(boundaries, metrics, fill.index);
        final fx = x0 + (x1 - x0) * fill.fraction;
        final clipped = fx.clamp(left, right);
        if (clipped > left) {
          path.addRect(Rect.fromLTRB(left, top, clipped, bottom));
        }
      }
    }
    return path;
  }

  @override
  bool shouldRepaint(covariant _SweepPainter old) =>
      old.position != position ||
      old.base != base ||
      old.highlight != highlight ||
      old.timeline != timeline ||
      old.charZoom != charZoom ||
      old.zoomGlyph != zoomGlyph ||
      old.typewriter != typewriter ||
      old.cursorColor != cursorColor ||
      old.originX != originX ||
      old.lineStatePainter != lineStatePainter;
}

// ── PV canvas ─────────────────────────────────────────────────────────

/// Text PV renderer (drawn from folia-major Lumiere lyricWindow): Only present the **currently
/// playing line** (no preview of the next line, no collapse of the old line) - central ambient
/// light → word by word flying in to reveal (special effects layer: dark background according to
/// visual line cropping to the words already in place, flying in words using the current playing
/// color + glow) → highlight (word by word / whole sentence) → cloud chamber trail → four-ray flash
/// point. Lyrics are gradually displayed from special effects to complete, rather than the entire
/// sentence being visible at the beginning.
class _PvPainter extends CustomPainter {
  final _LyricsViewWidgetState state;
  const _PvPainter(this.state);

  @override
  void paint(Canvas canvas, Size size) {
    final w = state.widget;
    final idx = state._currentLineIndex;
    if (idx < 0 || idx >= w.lyrics.length) return;
    final timeline = state._timelines[idx];
    if (timeline.isEmpty) return;
    final measured = state._measureFor(
      idx,
      state._lastMaxWidth,
      timeline,
      state._profileForLine(idx),
      state._styleForLine(idx),
    );
    final tp = measured.base;
    final originY = math.max(0.0, (size.height - tp.height) / 2);
    // Text left edge = PV canvas base + centering compensation (paragraph shrink-to-fit).
    final originX = _kHPadding + measured.originX;
    final center = Offset(size.width / 2, originY + tp.height / 2);

    // 1) Center ambient light
    final glowR = size.width * 0.55;
    canvas.drawCircle(
      center,
      glowR,
      Paint()
        ..shader = RadialGradient(
          colors: [
            w.accentColor.withValues(alpha: 0.10),
            w.accentColor.withValues(alpha: 0.0),
          ],
        ).createShader(Rect.fromCircle(center: center, radius: glowR)),
    );

    // 2) Current line of text: When the animation is in progress, only the part that says "has flown into position" will be drawn (dark bottom button
    // The visual line is cropped to the left edge of the first word that has not been reached); after reveal is completed, it enters the normal dark bottom of the entire line.
    final n = timeline.graphemes.length;
    final revealing =
        state._pvRevealT < 1 && state._pvFlyFrom.length == n && n > 0;
    final dim = state._pvDimPainter(timeline.text);
    if (revealing) {
      // The revealed right edge of each visual line = the left edge of the first unreached word (or the right edge of the line if the entire line is reached).
      final edges = List<double>.generate(
        measured.metrics.length,
        (l) => originX + measured.metrics[l].left + measured.metrics[l].width,
      );
      for (var i = 0; i < n; i++) {
        if (state._pvCharProgress(i, n) >= 1) continue;
        final l = measured.boundaries[i].line;
        final x = originX + measured.boundaries[i].x;
        if (x < edges[l]) edges[l] = x;
      }
      canvas.save();
      for (var l = 0; l < measured.metrics.length; l++) {
        final left = originX + measured.metrics[l].left;
        if (edges[l] <= left) continue;
        // Note +originY: dim is drawn in (originX, originY), and the cropping zone must be in the same coordinate system.
        canvas.clipRect(
          Rect.fromLTRB(
            left,
            originY + measured.lineTops[l],
            edges[l],
            originY + measured.lineBottoms[l],
          ),
        );
      }
      dim.paint(canvas, Offset(originX, originY));
      canvas.restore();
    } else {
      // Normal: whole row of dark bottom + slight breathing.
      final breath = math.sin(state._pvClock * 2 * math.pi / 3.4);
      canvas.save();
      canvas.translate(0, breath * 2.0);
      dim.paint(canvas, Offset(originX, originY));
      canvas.restore();
    }

    // 3) Highlight: Lyrics with verbatim timestamps change color word by word; normal LRC the entire sentence changes color together
    // (The start of the line fades in, consistent with the list view's sentence-by-sentence color change).
    final fill = graphemeFillAt(timeline, state._interpolatedPosition());
    if (!timeline.hasWordTimestamps) {
      final ramp = _lineColorRamp(timeline, state._interpolatedPosition());
      if (ramp > 0) {
        canvas.save();
        if (ramp < 1) {
          canvas.saveLayer(
            Rect.fromLTWH(0, 0, size.width, size.height),
            Paint()..color = Colors.white.withValues(alpha: ramp),
          );
        }
        for (var l = 0; l < measured.metrics.length; l++) {
          canvas.clipRect(
            Rect.fromLTRB(
              originX + measured.metrics[l].left,
              originY + measured.lineTops[l],
              originX + measured.metrics[l].left + measured.metrics[l].width,
              originY + measured.lineBottoms[l],
            ),
          );
        }
        measured.highlight.paint(canvas, Offset(originX, originY));
        canvas.restore();
        // ⚠️ When `ramp < 1`, an extra layer of saveLayer is pressed on it, and it must be played again: previously only
        // After restoring once, the layer stack is uneven ⇒ The rendering library directly throws "save() more than restore()
        // "once" assertion, screen damage (normal LRC will only be stepped on when the entire sentence fades in, so
        // It manifests itself as an occasional flicker of bad frames, rather than a steady recurrence).
        if (ramp < 1) canvas.restore();
      }
    } else {
      for (var i = 0; i < timeline.graphemes.length; i++) {
        final sungFull = i < fill.index;
        final sungPart = !sungFull && i == fill.index;
        if (!sungFull && !sungPart) continue;
        final b = measured.boundaries[i];
        final x0 = originX + b.x;
        // The right edge of the word at the end of the line (the rightmost word in the first line of automatic line wrapping) is taken from the right edge of the visual line, otherwise the word
        // The cropping band collapse is skipped - the root cause of "the text on the rightmost side of the first line does not change color".
        var x1 =
            originX + _glyphRightX(measured.boundaries, measured.metrics, i);
        if (sungPart) {
          x1 = x0 + (x1 - x0) * fill.fraction;
        }
        if (x1 <= x0) continue;
        final wob = math.sin(state._pvClock * 2 * math.pi / 3.4 + i * 0.55);
        canvas.save();
        canvas.translate(0, wob * 3.0);
        canvas.clipRect(
          Rect.fromLTRB(
            x0,
            originY + measured.lineTops[b.line],
            x1,
            originY + measured.lineBottoms[b.line],
          ),
        );
        measured.highlight.paint(canvas, Offset(originX, originY));
        canvas.restore();
      }
    }

    // 4) Revealing characters flying in (special effects layer): Characters that are not in place fly into place by Bezier, and use "current
    // Play color + glow + zoom pop-in - the look and feel transitions from special effects to full lyrics instead of
    // Show the entire sentence at the beginning.
    if (revealing) {
      for (var i = 0; i < n; i++) {
        final t = state._pvCharProgress(i, n);
        if (t <= 0 || t >= 1) continue;
        final b = measured.boundaries[i];
        // The center of the word at the end of the line is calculated from the right edge of the visual line (see _glyphRightX).
        final fx =
            originX + _glyphCenterX(measured.boundaries, measured.metrics, i);
        final fy =
            originY +
            measured.lineTops[b.line] +
            (measured.lineBottoms[b.line] - measured.lineTops[b.line]) / 2;
        final p = state._flyPos(fx, fy, state._pvFlyFrom[i].offset, t);
        final g = state._pvGlyphPainter(
          timeline.graphemes[i].char,
          alpha: math.min(1.0, t * 2.5),
        );
        canvas.save();
        canvas.translate(p.dx, p.dy);
        canvas.rotate(state._pvFlyFrom[i].rot * (1 - t));
        canvas.scale(1.0 + 0.35 * (1 - t));
        canvas.translate(-g.width / 2, -g.height / 2);
        g.paint(canvas, Offset.zero);
        canvas.restore();
      }
    }

    // 4) Cloud Chamber Trail
    for (final p in state._pvParticles) {
      final k = p.age / p.life;
      final a = (1 - k) * 0.5;
      if (a <= 0.01) continue;
      canvas.drawCircle(
        p.pos,
        p.size * (1 - 0.5 * k),
        Paint()..color = w.accentColor.withValues(alpha: a),
      );
    }

    // 5) Four-point flash point
    for (final s in state._pvSparkles) {
      final k = s.age / _kPvSparkleLife;
      final r = 9.0 + 16.0 * k;
      final a = (1 - k).clamp(0.0, 1.0);
      if (a <= 0.02) continue;
      _drawPvStar(canvas, s.pos, r, a, state._currentColor);
    }
  }

  @override
  bool shouldRepaint(covariant _PvPainter old) => true;
}

/// Pre-rendered hollow word fragments (stroked text), bucketed and cached according to
/// character/font size/transparency.
class _EchoPicture {
  final ui.Picture picture;
  final double width;
  final double height;
  const _EchoPicture(this.picture, this.width, this.height);
}

/// The falling layer of the meteor falling: covers the entire lyrics viewport, responsible for "the
/// words floating to the bottom of the screen and stacking".
///
/// Why it must be a separate layer: The canvas of the in-line [_MotionLinePainter] is only one line
/// high, and it cannot be drawn to the bottom of the screen, nor can it be "stacked" (the settled
/// words must always stay there, and belong to the state of the entire viewport, not to a certain
/// line). Moreover, there is a ShaderMask that fades up and down on the outer layer of the lyrics
/// list. The falling layer must be placed **outside** it, otherwise the words that fall to the
/// bottom will fade out together.
class _MeteorLayerPainter extends CustomPainter {
  final _LyricsViewWidgetState state;
  const _MeteorLayerPainter(this.state);

  @override
  void paint(Canvas canvas, Size size) => state._paintMeteorLayer(canvas, size);

  @override
  bool shouldRepaint(covariant _MeteorLayerPainter old) => true;
}

/// ECHO Background layer: The hollow word fragments exploded by the lyrics drift, rotate, and fade
/// out.
class _EchoPainter extends CustomPainter {
  final _LyricsViewWidgetState state;
  const _EchoPainter(this.state);

  @override
  void paint(Canvas canvas, Size size) {
    final frags = state._echoFragments;
    if (frags.isEmpty) return;
    for (final f in frags) {
      final k = f.age / f.life;
      final alpha = (1 - k) * (1 - k);
      if (alpha <= 0.02) continue;
      final pic = state._echoPictureFor(
        f.char,
        state._profileForLine(state._currentLineIndex).fontSize * f.scale,
        state._playedColor,
        alpha * 0.85,
      );
      canvas.save();
      canvas.translate(f.pos.dx, f.pos.dy);
      canvas.rotate(f.rot);
      canvas.scale(1.0 - 0.3 * k);
      canvas.translate(-pic.width / 2, -pic.height / 2);
      canvas.drawPicture(pic.picture);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant _EchoPainter old) => true;
}

/// Mixed mode special effects layer: whichever style is selected for the current sentence will be
/// drawn - the hollow word fragments of the ECHO sentence drift, the cloud chamber track of the PV
/// sentence and the four-point flash point of the singing word. This layer is empty (not drawn) for
/// other styles.
///
/// The fragmented part is directly entrusted to [_EchoPainter] and Flashpoint reuse [_drawPvStar]
/// to ensure that it is completely consistent with the look and feel of a single style.
class _MixedFxPainter extends CustomPainter {
  final _LyricsViewWidgetState state;
  const _MixedFxPainter(this.state);

  @override
  void paint(Canvas canvas, Size size) {
    _EchoPainter(state).paint(canvas, size);
    // PV stage with the whole sentence centered (Pure PV style or mixed mode to draw PV): [_PvPainter] himself
    // I have already drawn tracks and flash points. If I draw them again here, I will double stroke them. ⇒ Skip them directly.
    if (state._pvCenteredStage()) return;
    for (final p in state._pvParticles) {
      final k = p.age / p.life;
      final a = (1 - k) * 0.5;
      if (a <= 0.01) continue;
      canvas.drawCircle(
        p.pos,
        p.size * (1 - 0.5 * k),
        Paint()..color = state.widget.accentColor.withValues(alpha: a),
      );
    }
    for (final s in state._pvSparkles) {
      final k = s.age / _kPvSparkleLife;
      final r = 8.0 + 13.0 * k;
      final a = (1 - k).clamp(0.0, 1.0);
      if (a <= 0.02) continue;
      _drawPvStar(canvas, s.pos, r, a, state._currentColor);
    }
  }

  @override
  bool shouldRepaint(covariant _MixedFxPainter old) => true;
}

// ── Redraw layer verbatim (meteor / drop / burst / cube / punch / wave) ────────────

/// These styles are redrawn verbatim by [_MotionLinePainter], rather than "the entire line of
/// TextPainter plus a layer of Transform". Only the current sentence in the list uses it, other
/// lines still use [_SweepPainter].
bool _isMotionStyle(LyricAnimationStyle s) =>
    s == LyricAnimationStyle.meteor ||
    s == LyricAnimationStyle.drop ||
    s == LyricAnimationStyle.burst ||
    s == LyricAnimationStyle.cube ||
    s == LyricAnimationStyle.punch ||
    s == LyricAnimationStyle.wave;

/// easeOutCubic: Use it for entry-level displacement/transparency to avoid the mechanical feel of
/// linear acceleration.
double _easeOutCubic(double t) {
  final x = t.clamp(0.0, 1.0);
  return 1 - math.pow(1 - x, 3).toDouble();
}

/// easeOutBack: At the end **overshoot and then rebound** (for ejection/three-dimensional
/// screw-in).
///
/// This is the source of "impact": the characters do not stop in place at a constant speed, but hit
/// and bounce before they stop.
double _easeOutBack(double t) {
  final x = (t.clamp(0.0, 1.0) - 1);
  const c1 = 1.70158;
  const c3 = c1 + 1;
  return 1 + c3 * x * x * x + c1 * x * x;
}

/// Verbatim TextPainter caching.
///
/// Each frame of these styles must be drawn word by word (about 20 words per sentence), and every
/// time a new TextPainter is created, it must be re-layouted. Doing it frame by frame will
/// inevitably drop frames ⇒ Cache according to "Word + Hue + Transparency Bucket". [sig] is the
/// font/weight/line height signature. If it changes, the entire table will be cleared (switching
/// style/mixed mode in other words).
class _GlyphTextCache {
  final Map<String, TextPainter> _cache = {};
  String _sig = '';

  TextPainter get({
    required String ch,
    required String variant,
    required String sig,
    required TextStyle Function() build,
  }) {
    if (_sig != sig) {
      _cache.clear();
      _sig = sig;
    }
    final key = '$ch|$variant';
    final hit = _cache[key];
    if (hit != null) return hit;
    final tp = TextPainter(
      text: TextSpan(text: ch, style: build()),
      textDirection: TextDirection.ltr,
    )..layout();
    // The upper limit is: long lyrics + multiple levels of transparency. You can save up to hundreds of lines. If you exceed the limit, you will have to start over.
    if (_cache.length > 320) _cache.clear();
    _cache[key] = tp;
    return tp;
  }
}

/// Full sentence redrawer in verbatim style.
///
/// The design caliber is aligned with "Text PV" and "Echo Fragment": the recognition of those two
/// styles comes from **word-by-word drawing + ambient lighting effects + spatial movement**, rather
/// than applying a little displacement/scaling to the entire line. The four styles in the previous
/// version were the latter, and there was almost no difference between them (user feedback said
/// "the effect looks almost the same"), so the whole was remade into "each has a clear direction of
/// movement + landing/explosion feedback":
///
/// - `meteor` Meteor Fall: The whole sentence lights up together first, and the sung words float away from the grid (see details
/// [_paintMeteor]; floats to the bottom of the screen and stacks and is taken over by [_MeteorLayerPainter])
/// - `drop` Gravity Fall: The sung words fall from above, bounce when touching the ground, flatten and rebound + impact halo and debris
/// - `burst` Left and right ejection: odd and even characters are ejected from the left/right at high speed respectively, smear + overshoot rebound + radiation
/// - `cube` Three-dimensional screw-in: The thickness and projection of the word block are screwed in around the vertical axis, and the characters continue to rotate (true 3D look and feel)
/// - `punch` Impact explosion: 2.4 times of shrinking into place when singing words + double shock wave ring + speed line, retreating far before singing words
/// - `wave` Water wave reflection: up and down word by word, there is a mirror reflection below the line fading out with the wave
///
/// ⚠️ Only use canvas transformation to draw, **do not change font size** (font size change = line
/// height change = entire list rearrangement).
class _MotionLinePainter extends CustomPainter {
  final _MeasuredLine measured;
  final _StyleProfile profile;
  final LyricAnimationStyle style;
  final LyricLineTimeline timeline;
  final Duration position;

  /// Wall Clock Seconds (advanced in playback only): Drives heave/rotation/oscillation.
  final double clock;

  final Color baseColor;
  final Color playedColor;
  final Color currentColor;
  final _GlyphTextCache glyphs;
  final double charZoom;

  /// Special for meteor falling: when it is true, the "finished words" will not fall within the
  /// line, but will be handed over directly to [_MeteorLayerPainter] that fills the viewport
  /// (floating all the way to the bottom of the screen and stacked).
  ///
  /// ⚠️ Must be on and off at the same time as the switch of the falling layer (both provided by
  /// `_meteorEscapes`): if it is on, the words will be removed from the line, if it is off, you
  /// must finish it in the line yourself, otherwise the words will disappear out of thin air.
  final bool meteorEscapes;

  /// Exclusive for meteor falling: off-frame time for each word (milliseconds, see
  /// [meteorEscapeMs]).
  ///
  /// In the industry, press it to judge "whether this character has passed the baton". When the
  /// value is null, return to `endTime` (inline falling drawing method of short viewport, there is
  /// no falling layer at this time, and there is no handover).
  final List<int>? meteorEscapeMs;

  const _MotionLinePainter({
    required this.measured,
    required this.profile,
    required this.style,
    required this.timeline,
    required this.position,
    required this.clock,
    required this.baseColor,
    required this.playedColor,
    required this.currentColor,
    required this.glyphs,
    this.charZoom = 1.0,
    this.meteorEscapes = false,
    this.meteorEscapeMs,
  });

  /// The number of seconds this sentence has elapsed (the time base for entry-type animations).
  ///
  /// No need to use [phase]: the phase of a long sentence runs very slowly, and the word-by-word
  /// entry will be stretched to several seconds.
  double get _lineSeconds {
    final ms = (position - timeline.lineStart).inMilliseconds;
    return (ms / 1000.0).clamp(0.0, 600.0);
  }

  double _cx(int i) =>
      measured.originX +
      _glyphCenterX(measured.boundaries, measured.metrics, i);

  double _cy(int i) {
    final b = measured.boundaries[i];
    return (measured.lineTops[b.line] + measured.lineBottoms[b.line]) / 2;
  }

  String get _glyphSig =>
      '${profile.fontSize}|${profile.weight}|${profile.lineHeight}';

  /// Get the word painter of a certain word (according to hue + transparency bucket + whether with
  /// glow cache).
  TextPainter _glyphPainter(
    int i, {
    required Color color,
    required double alpha,
    bool glow = false,
  }) {
    final bucket = _LyricsViewWidgetState._alphaBucket(alpha);
    final key =
        '${color.toARGB32()}|${glow ? 1 : 0}|$bucket|${glow ? profile.glowFar.round() : 0}';
    return glyphs.get(
      ch: timeline.graphemes[i].char,
      variant: key,
      sig: _glyphSig,
      build: () => TextStyle(
        fontSize: profile.fontSize,
        fontWeight: profile.weight,
        height: profile.lineHeight,
        color: color.withValues(alpha: bucket),
        shadows: glow && profile.glowFar > 0
            ? <Shadow>[
                Shadow(
                  color: color.withValues(alpha: 0.45),
                  blurRadius: profile.glowNear,
                ),
                Shadow(
                  color: color.withValues(alpha: 0.26),
                  blurRadius: profile.glowFar,
                ),
              ]
            : null,
      ),
    );
  }

  /// Draw a word: Using the center of the word as the anchor point, you can superimpose scaling/3D
  /// flip/plane rotation/drag/squash.
  ///
  /// When [ghosts] > 0, stack several low-transparency copies in the ([ghostDx], [ghostDy])
  /// direction as moving shadows (falling is dragging vertically upward, ejection is dragging
  /// horizontally).
  void _drawGlyph(
    Canvas canvas,
    int i, {
    required Color color,
    required double alpha,
    bool glow = false,
    double dx = 0,
    double dy = 0,
    double scale = 1.0,
    double sx = 1.0,
    double sy = 1.0,
    double rotY = 0,
    double rotZ = 0,
    double persp = 0.0015,
    int ghosts = 0,
    double ghostDx = 0,
    double ghostDy = 0,
    double ghostAlpha = 0.24,
  }) {
    if (alpha <= 0.02) return;
    final cx = _cx(i) + dx;
    final cy = _cy(i) + dy;
    for (var k = ghosts; k >= 1; k--) {
      final ga = alpha * ghostAlpha / k;
      if (ga <= 0.02) continue;
      _paintGlyphTp(
        canvas,
        _glyphPainter(i, color: color, alpha: ga),
        cx + ghostDx * k,
        cy + ghostDy * k,
        scale,
        sx,
        sy,
        rotY,
        rotZ,
        persp,
      );
    }
    _paintGlyphTp(
      canvas,
      _glyphPainter(i, color: color, alpha: alpha, glow: glow),
      cx,
      cy,
      scale,
      sx,
      sy,
      rotY,
      rotZ,
      persp,
    );
  }

  void _paintGlyphTp(
    Canvas canvas,
    TextPainter tp,
    double cx,
    double cy,
    double scale,
    double sx,
    double sy,
    double rotY,
    double rotZ,
    double persp,
  ) {
    canvas.save();
    canvas.translate(cx, cy);
    if (rotY != 0) {
      // Perspective: When turned to the side, the words will be squashed, which is exactly the look and feel of "the physical words turned over".
      canvas.transform(
        (Matrix4.identity()
              ..setEntry(3, 2, persp)
              ..rotateY(rotY)
              ..rotateZ(rotZ))
            .storage,
      );
    } else if (rotZ != 0) {
      canvas.rotate(rotZ);
    }
    if (scale != 1.0 || sx != 1.0 || sy != 1.0) {
      canvas.scale(scale * sx, scale * sy);
    }
    tp.paint(canvas, Offset(-tp.width / 2, -tp.height / 2));
    canvas.restore();
  }

  /// Sung/current/unsung three-level coloring (the same set of three lyrics colors as the sweep
  /// view).
  Color _toneOf(int i, ({int index, double fraction}) fill) => i < fill.index
      ? playedColor
      : (i == fill.index ? currentColor : baseColor);

  /// The transparency of the unsung characters.
  ///
  /// ⚠️ You cannot use 0.26 before the beginning of the sentence (`fill.index < 0`, such as the
  /// beginning of the whole song / seek before the line) - that will make the whole sentence fade
  /// to the point of being invisible, which is exactly the look and feel of "the lyrics disappear
  /// after changing the style". At this time, it was raised to 0.45, which seemed like "I haven't
  /// spoken yet, but the words are there."
  double _alphaOf(int i, ({int index, double fraction}) fill) =>
      i <= fill.index ? 1.0 : (fill.index < 0 ? 0.45 : 0.26);

  @override
  void paint(Canvas canvas, Size size) {
    if (timeline.isEmpty) return;
    final n = timeline.graphemes.length;
    if (n == 0) return;
    final fill = graphemeFillAt(timeline, position);
    final dy = math.max(0.0, (size.height - measured.base.height) / 2);
    canvas.save();
    canvas.translate(0, dy);
    switch (style) {
      case LyricAnimationStyle.meteor:
        _paintMeteor(canvas, size, fill, n);
      case LyricAnimationStyle.drop:
        _paintDrop(canvas, size, fill, n);
      case LyricAnimationStyle.burst:
        _paintBurst(canvas, size, fill, n);
      case LyricAnimationStyle.cube:
        _paintCube(canvas, size, fill, n);
      case LyricAnimationStyle.punch:
        _paintPunch(canvas, size, fill, n);
      case LyricAnimationStyle.wave:
        _paintWave(canvas, size, fill, n);
      default:
        measured.base.paint(canvas, Offset(measured.originX, 0));
    }
    canvas.restore();
  }

  // ──meteor: meteor falling ─────────────────────────────────────────────
  //
  // The opposite direction to drop: drop means "the sung words are smashed down from above and fall into their own positions",
  // Meteor means "the whole sentence lights up together first, and then the sung words float away from the grid".
  //
  // So the time base is completely different: **The fall of each word starts from its endTime (the moment when it is sung),
  // Instead of pushing from fill.index. In this way, the "words being sung" in the same screen still remain intact.
  // In terms of grid position, the "finished words" have already started to go down - the user wants to "display the whole sentence first, and then fall down word by word"
  // It is this time difference that allows you to see these two states at the same time in any frame.
  //
  // There are two types of fall trajectories:
  // - [meteorEscapes] is true (half screen/full screen): as soon as the word is sung, the whole coin will be handed over to the falling layer**
  // ([_MeteorLayerPainter], covering the viewport), slowly rotating all the way + swinging left and right to the screen
  // bottom and randomly stacked. The inline canvas is only one line high, and cannot draw the bottom of the screen, nor can it draw stacks.
  // - is false (single row slots and other short viewports): Return to the old drawing method of "burning out if it falls within a row", at least
  // The semantics of "dropping down word by word" are retained and the words will not disappear out of thin air.
  void _paintMeteor(
    Canvas canvas,
    Size size,
    ({int index, double fraction}) fill,
    int n,
  ) {
    final fs = profile.fontSize;
    // The whole line appears together: within 0.34 seconds, the whole sentence goes from light to real and rises to the top at the same time. This is "show the current
    // The beat that plays the entire lyric" is different from the word-by-word staggered entrance of drop/burst/cube/punch.
    final lineIn = _easeOutCubic((_lineSeconds / 0.34).clamp(0.0, 1.0));
    const fallDur = 0.72; // Single word falling time (seconds)
    final fallDist = fs * 2.3; // Falling distance: too short to read "swipe down"

    /// Falling displacement: p^1.5 - Compared with pure free fall (p^2), there is a significant
    /// displacement in the front section. The pure gravity curve will cause the words to barely
    /// leave the line in the 70% time window, and only rush out in the last few frames. A random
    /// frame will look like "not moving" (the same reason as the previous batch of style
    /// overturns).
    double fallOf(double kk) =>
        math.pow(kk.clamp(0.0, 1.0), 1.5).toDouble() * fallDist;

    for (var i = 0; i < n; i++) {
      final g = timeline.graphemes[i];
      final isCurrent = i == fill.index;
      final tone = _toneOf(i, fill);
      // The number of seconds passed since leaving the grid; <= 0 means it has not reached the point yet (including singing), and the words remain on the grid.
      // ⚠️ When there is a falling layer, you must use the same off-grid timetable as the transmitter, otherwise the lines will still be complete
      // The character of, another one is drawn on the falling layer ⇒ The same character is divided into two.
      final escapeMs = meteorEscapeMs != null && i < meteorEscapeMs!.length
          ? meteorEscapeMs![i]
          : g.endTime.inMilliseconds;
      final double tFall = (position.inMilliseconds - escapeMs) / 1000.0;

      // Entry: The entire sentence is synchronized (not verbatim), so here we only follow lineIn.
      var dy = (1 - lineIn) * fs * 0.55;
      // The unsung words are 0.62: the whole sentence must be "clearly understood first", and the 0.26 level is used to sweep the style.
      var alpha = (i <= fill.index ? 1.0 : 0.62) * (0.42 + 0.58 * lineIn);
      var scale = 1.0;
      var k = 0.0;

      if (tFall > 0) {
        // Aftermath: After the words fly away, a very faint afterimage remains in place. Without it, the entire line will be read to the end of the sentence.
        // It is almost empty (only the current word and the next few unsung words remain), and the user will think that "the lyrics are lost"——
        // This is an old pitfall that this project has encountered in other styles. It does not participate in the fall, but is only a "singing trace".
        if (meteorEscapes) {
          // Pass the baton to the falling layer: at the same time, the falling layer will generate an identical word in its original position.
          // Gone with the wind, draw this side of the line again and it will become "divided into two", so only the remaining traces will be left.
          _drawGlyph(
            canvas,
            i,
            color: playedColor,
            alpha: 0.13 * (0.42 + 0.58 * lineIn) * math.min(1.0, tFall / 0.3),
          );
          continue;
        }
        k = (tFall / fallDur).clamp(0.0, 1.0);
        _drawGlyph(
          canvas,
          i,
          color: playedColor,
          alpha: 0.14 * (0.42 + 0.58 * lineIn) * math.min(1.0, k * 2.4),
        );
        dy += fallOf(k);
        // The tail section burns out: It doesn’t “disappear at the point”, but burns out like a meteor.
        alpha *= 1 - math.pow(k, 2.6).toDouble();
        scale = 1.0 - 0.16 * (fallOf(k) / fallDist); // Go farther and shrink a little, strengthen the depth
      } else if (isCurrent) {
        // The word being sung: the brightest in the whole sentence, first give a little potential energy of "will be thrown out" - in the following words
        // The progress floats up slightly + zooms in. When p→1, it just catches the first frame of the fall.
        final p = fill.fraction.clamp(0.0, 1.0);
        dy -= 2.2 * p;
        scale = 1.0 + 0.07 * p;
      }

      // 1) Comet tail: A **cone-shaped light band** is pulled upward from the head (from thick to thin, from bright to dark).
      // Shooting stars can be recognized by this light; just stacking a few copies of translucent characters will make them mushy.
      if (k > 0.02) {
        final tailLen = fs * (0.70 + 1.30 * k); // The further you throw it, the longer the tail becomes.
        final cx0 = _cx(i);
        final cy0 = _cy(i) + dy;
        final tailTop = Offset(cx0, cy0 - tailLen);
        // Outer layer of soft light: A wider and lighter stroke is padded underneath so that the trail has a "glowing" thickness.
        // Otherwise the thin line of 1~2dp is almost invisible on the phone.
        canvas.drawLine(
          tailTop,
          Offset(cx0, cy0),
          Paint()
            ..strokeCap = StrokeCap.round
            ..strokeWidth = fs * 0.30
            ..color = tone.withValues(alpha: alpha * 0.13),
        );
        // The inner core is whiter: the trail drawn out by pure lyrics green is like grass, not like a shooting star.
        final bright = Color.lerp(tone, Colors.white, 0.60) ?? tone;
        const segs = 3;
        for (var j = 0; j < segs; j++) {
          final a = alpha * (0.50 - 0.11 * j);
          if (a <= 0.02) continue;
          canvas.drawLine(
            Offset(cx0, cy0 - tailLen * (j / segs)),
            Offset(cx0, cy0 - tailLen * ((j + 1) / segs)),
            Paint()
              ..strokeCap = StrokeCap.round
              ..strokeWidth = fs * (0.17 - 0.037 * j)
              ..color = (j == 0 ? bright : tone).withValues(alpha: a),
          );
        }
        // 2) Motion after-image: A light character above the head complements the sense of continuity of "just flying out of the grid".
        // Leave only one copy - multiple copies will be mixed with the light band, and the shape will not be visible.
        _drawGlyph(
          canvas,
          i,
          color: tone,
          alpha: alpha * 0.3,
          dy: dy - math.max(3.0, fs * 0.22),
          scale: scale * 0.96,
        );
        // 3) Embers: A few grains of bright dust scattered upward along the light band (fixed phase ⇒ pause means stationary).
        _paintMeteorSparks(canvas, i, cx0, cy0, tailLen, alpha);
        // 4) Lit head: There is a white spot on the lower edge of the word, like a burning meteor.
        final hot = Color.lerp(tone, Colors.white, 0.85) ?? tone;
        canvas.drawCircle(
          Offset(cx0, cy0 + fs * 0.36),
          math.max(1.0, fs * 0.085 * (1 - k)),
          Paint()..color = hot.withValues(alpha: alpha * 0.55),
        );
      }

      _drawGlyph(
        canvas,
        i,
        color: tone,
        alpha: alpha,
        // Glow on the head: The key to lengthening the tail is "bright head + dark tail".
        glow: k > 0 ? true : isCurrent,
        dy: dy,
        scale: scale,
      );
    }
  }

  /// Meteor embers: bright dust that spreads upward along the comet's tail, becoming thinner and
  /// smaller toward the tail.
  ///
  /// The phase is only related to "word index + sequence number" and is not random with the frame.
  /// ⇒ The sparks are still when paused, and they only swing slowly with [clock] during playback,
  /// and will not flicker like noise.
  void _paintMeteorSparks(
    Canvas canvas,
    int i,
    double cx,
    double cy,
    double tailLen,
    double alpha,
  ) {
    final fs = profile.fontSize;
    for (var j = 0; j < 3; j++) {
      final t = (j + 1) / 4; // Tail 25% / 50% / 75%
      final ph = i * 1.7 + j * 2.1;
      final lateral = math.sin(ph + clock * 2.4) * fs * (0.14 + 0.22 * t);
      final a = alpha * (0.40 - 0.09 * j);
      if (a <= 0.02) continue;
      canvas.drawCircle(
        Offset(cx + lateral, cy - tailLen * t),
        math.max(0.5, fs * 0.032 * (1 - 0.22 * j)),
        Paint()..color = currentColor.withValues(alpha: a),
      );
    }
  }

  // ── drop: gravity fall ───────────────────────────────────────────────
  //
  // The words sung are **smashed down from above** (free fall + bouncing when touching the ground). They will be flattened when they hit the ground and then rebound.
  // At the same time, a ring of impact halo and a few debris were splashed; the words that were not sung were suspended a little above, waiting for their place, and the words that had been sung were
  // Stay where you are. The whole sentence reads like "the words are thrown into position one by one", with the emphasis falling on the words.
  void _paintDrop(
    Canvas canvas,
    Size size,
    ({int index, double fraction}) fill,
    int n,
  ) {
    final fs = profile.fontSize;
    final fallDist = fs * 0.95 + 8;
    for (var i = 0; i < n; i++) {
      final isCurrent = i == fill.index;
      final isSung = i < fill.index;
      var dy = 0.0;
      var sx = 1.0;
      var sy = 1.0;
      var alpha = _alphaOf(i, fill);
      var ghosts = 0;
      var ghostDy = 0.0;
      var ghostAlpha = 0.24;
      double p = 0;
      if (isCurrent) {
        p = fill.fraction.clamp(0.0, 1.0);
        // ⚠️ Key: The drop must cover **the entire word window** (gravity acceleration p^2.4), not just the front
        // tens of milliseconds. Otherwise, if you look at a random frame, the current character has already landed ⇒ The four styles look the same
        // There is no difference when swiping normally (the root cause of user feedback that "the effect is almost the same").
        final fall = math.pow(p, 2.4).toDouble();
        dy = -(1 - fall) * fallDist;
        // The last 12% of the landing squashes → bounces back.
        final squash = math.sin(math.pi * ((p - 0.88) / 0.12).clamp(0.0, 1.0));
        sy = 1 - 0.24 * squash;
        sx = 1 + 0.22 * squash;
        // The falling process is from light to solid: the top is almost transparent ⇒ The previous line of lyrics will not be obscured.
        alpha = 0.30 + 0.70 * fall;
        if (fall < 0.995) {
          ghosts = 3;
          ghostDy = -(6 + (1 - fall) * 10);
          ghostAlpha = 0.30;
        }
      } else if (!isSung) {
        // Unsung: Hanging above and waiting for a seat, giving the clue that "it hasn't fallen yet".
        dy = -fs * 0.18;
      }
      _drawGlyph(
        canvas,
        i,
        color: _toneOf(i, fill),
        alpha: alpha,
        glow: isCurrent || isSung,
        dy: dy,
        sx: sx,
        sy: sy,
        ghosts: ghosts,
        ghostDy: ghostDy,
        ghostAlpha: ghostAlpha,
      );
      if (isCurrent) _paintDropImpact(canvas, i, p);
    }
  }

  /// Impact Aura + Debris at the landing point.
  void _paintDropImpact(Canvas canvas, int i, double p) {
    final k = ((p - 0.86) / 0.14).clamp(0.0, 1.0);
    if (k <= 0 || k >= 1) return;
    final fs = profile.fontSize;
    final cx = _cx(i);
    final cy = _cy(i) + fs * 0.46;
    final grow = _easeOutCubic(k);
    final rx = fs * (0.30 + 1.35 * grow);
    final a = (1 - k) * 0.55;
    canvas.drawOval(
      Rect.fromCenter(center: Offset(cx, cy), width: rx * 2, height: rx * 0.6),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(0.7, 2.8 * (1 - k))
        ..color = currentColor.withValues(alpha: a),
    );
    // Debris: Bounces to the left and right (fixed at 4, negligible cost).
    for (var j = 0; j < 4; j++) {
      final dir = j.isEven ? -1.0 : 1.0;
      final spread = 0.55 + 0.35 * (j ~/ 2);
      final px = cx + dir * rx * spread;
      final py = cy - 4 - 9 * grow * (1 - k) - (j % 2) * 2;
      canvas.drawCircle(
        Offset(px, py),
        math.max(0.5, 1.7 * (1 - k)),
        Paint()..color = playedColor.withValues(alpha: a * 0.85),
      );
    }
  }

  // ── burst: left and right ejection ───────────────────────────────────────────────
  //
  // Odd numbers come in from the left and even numbers come in from the right at high speed (use easeOutBack to enter ⇒ over-bumping)
  // then rebound), with 3 layers of horizontal smearing; the sung words are continuously "pushed in" and exploded within the entire word window
  // A circle of radiating light. It’s completely different from the old slides where “the whole sentence advances horizontally”: word by word, alternating in both directions.
  void _paintBurst(
    Canvas canvas,
    Size size,
    ({int index, double fraction}) fill,
    int n,
  ) {
    final sec = _lineSeconds;
    final fs = profile.fontSize;
    for (var i = 0; i < n; i++) {
      final dir = i.isEven ? -1.0 : 1.0;
      // The whole sentence is entered: each word is played at the wrong peak, and each word is overshooted before settling.
      final enterT = ((sec - i * 0.03) / 0.44).clamp(0.0, 1.0);
      final enter = _easeOutBack(enterT);
      var dx = dir * (1 - enter) * (fs * 2.4);
      var scale = 1.0 + 0.45 * (1 - enterT);
      var ghosts = enterT < 0.995 ? 3 : 0;
      final isCurrent = i == fill.index;
      var rayK = 0.0;
      if (isCurrent) {
        // The sung words: The whole word window is "pushed in from the side" - when p=0, it is biased to the side and enlarged.
        // p→1 before falling back to its own grid position. In this way, you can see that the current word is being ejected in any frame.
        final p = fill.fraction.clamp(0.0, 1.0);
        final e = _easeOutCubic((p / 0.92).clamp(0.0, 1.0));
        dx += dir * (1 - e) * (fs * 1.15);
        scale *= 1.0 + 0.45 * (1 - e);
        if (e < 0.995) ghosts = 3;
        rayK = p;
      }
      _drawGlyph(
        canvas,
        i,
        color: _toneOf(i, fill),
        alpha: _alphaOf(i, fill),
        glow: isCurrent,
        dx: dx,
        scale: scale,
        ghosts: ghosts,
        // The smear remains on the "from" side, which reads as a speed afterimage.
        ghostDx: dir * 8,
        ghostAlpha: 0.30,
      );
      if (isCurrent) _paintBurstRays(canvas, i, rayK, dir);
    }
  }

  /// The radiating light at the moment of ejection into place.
  void _paintBurstRays(Canvas canvas, int i, double k, double dir) {
    if (k >= 0.99) return;
    final fs = profile.fontSize;
    final cx = _cx(i);
    final cy = _cy(i);
    final len = fs * (0.30 + 0.95 * k);
    final a = (1 - k) * (1 - k) * 0.55;
    final paint = Paint()
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 0.6 + 1.8 * (1 - k)
      ..color = currentColor.withValues(alpha: a);
    final inner = fs * 0.62;
    for (var j = 0; j < 6; j++) {
      final ang = -math.pi / 2 + j * math.pi / 3 + 0.18 * dir;
      final c = math.cos(ang);
      final s = math.sin(ang);
      canvas.drawLine(
        Offset(cx + c * inner, cy + s * inner),
        Offset(cx + c * (inner + len), cy + s * (inner + len)),
        paint,
      );
    }
  }

  // ── cube: three-dimensional screw-in ───────────────────────────────────────────────
  //
  // Each character is a **thick and projected character block**: rotated in from the side around the vertical axis (strong perspective +
  // Dark side copy simulates extrusion thickness + lower right shadow), breathes slightly after settling; the sung words continue
  // 360° rotation, light and dark changes with the light-receiving surface. This is the only "true 3D" look and feel among the four.
  void _paintCube(
    Canvas canvas,
    Size size,
    ({int index, double fraction}) fill,
    int n,
  ) {
    final sec = _lineSeconds;
    for (var i = 0; i < n; i++) {
      final enterT = ((sec - i * 0.035) / 0.52).clamp(0.0, 1.0);
      final enter = _easeOutBack(enterT);
      // Screw-in from -100°: The overshoot end will briefly cross 0°, like a block of text "stuck" into the seat.
      var rotY = -(1 - enter) * 1.75;
      var dy = 0.0;
      final isCurrent = i == fill.index;
      // Permanent Tilt: You can’t just rely on “turning to a certain angle” to see three dimensions – a random frame is often just right
      // Turn to the front view (rotY≈0), it looks like ordinary lyrics. So every word has a layer
      // Slowly swinging base inclination.
      // The phases are staggered by letter ⇒ Even if a certain frame happens to be motionless, the entire line is a "wall of staggered letter blocks".
      // Rather than a row of flat words (this is the reason why the previous version is most easily seen as ordinary lyrics).
      rotY += 0.24 * math.sin(i * 0.9 + clock * 0.55);
      if (isCurrent) {
        // The sung words rotate at a constant speed around the vertical axis (about 3.5 seconds, if it is too fast, it will be seen as flickering) + slightly suspended.
        rotY += 2 * math.pi * (clock * 0.29);
        dy = -1.4 * math.sin(clock * 2.2);
      }
      final color = _toneOf(i, fill);
      final alpha = _alphaOf(i, fill);
      // Light-receiving surface: When turned to the side, the entire surface is darkened (the smaller the cos, the darker).
      final lit = 0.62 + 0.38 * math.cos(rotY).abs();
      // 1) Projection: the dark shadow on the lower right, which mainly depends on the three-dimensional effect.
      _drawGlyph(
        canvas,
        i,
        color: Colors.black,
        alpha: alpha * 0.45,
        dx: 3.0,
        dy: dy + 4.0,
        rotY: rotY,
        persp: 0.0045,
      );
      // 2) Thickness: Keep a copy of "bottom right extrusion" (to ensure that it is also a solid block when you look directly at it), and then stack it
      // Rotation brings side offset.
      final offX = 2.2 - math.sin(rotY) * 5.0;
      final offY = 1.8;
      final sideColor = Color.lerp(color, Colors.black, 0.55) ?? color;
      // Downgrade for long sentences: 4 draws per word (projection + 3 layer thickness + front) when 20 words or more
      // The cost is higher frame by frame, and the thickness is reduced to 2 layers (the look and feel is almost the same).
      final thick = n > 18 ? 2 : 3;
      for (var k = thick; k >= 1; k--) {
        _drawGlyph(
          canvas,
          i,
          color: sideColor,
          alpha: alpha * 0.55 / k,
          dx: offX * k * 0.7,
          dy: dy + offY * k * 0.7,
          rotY: rotY,
          persp: 0.0045,
        );
      }
      // 3) Positive words.
      _drawGlyph(
        canvas,
        i,
        color: color,
        alpha: alpha * lit,
        glow: isCurrent,
        dy: dy,
        rotY: rotY,
        persp: 0.0045,
        scale: isCurrent
            ? 1.0 +
                  (charZoom - 1.0) *
                      0.4 *
                      math.sin(math.pi * fill.fraction.clamp(0.0, 1.0))
            : 1.0,
      );
    }
  }

  // ──Punch: impact burst ──────────────────────────────────────────────
  //
  // Each word itself is a "hit": the sung word suddenly shrinks from 2.4 times to the original position, and explodes twice at the same time
  // Shockwave and 8 speed lines; unsung words shrink and recede into perspective (0.74 + darkening), current words therefore
  // Always the one that stands out.
  void _paintPunch(
    Canvas canvas,
    Size size,
    ({int index, double fraction}) fill,
    int n,
  ) {
    final sec = _lineSeconds;
    for (var i = 0; i < n; i++) {
      final isCurrent = i == fill.index;
      final isSung = i < fill.index;
      var scale = isSung ? 1.0 : 0.74;
      var alpha = isSung ? 1.0 : _alphaOf(i, fill) * 0.85;
      double p = 0;
      if (isCurrent) {
        p = fill.fraction.clamp(0.0, 1.0);
        // It also fills the entire word window: the current word is retracted from 2.2 times all the way to 1.0 (it does not disappear in a flash).
        final e = _easeOutCubic(p);
        scale = 1.0 + 1.25 * (1 - e);
        alpha = 1.0;
      } else if (!isSung && fill.index < 0) {
        // Before the beginning of the sentence (fill.index == -1): The whole line has not been spoken yet, so don’t suppress the words.
        scale = 0.9;
        alpha = 0.45;
      }
      // Entire sentence entry: retracted from 1.3 times to 1 (staggered peak), superimposed with word-for-word explosion but not synchronized.
      final enterT = ((sec - i * 0.02) / 0.34).clamp(0.0, 1.0);
      scale *= 1.0 + 0.28 * (1 - _easeOutCubic(enterT));
      _drawGlyph(
        canvas,
        i,
        color: _toneOf(i, fill),
        alpha: alpha,
        glow: isCurrent,
        scale: scale,
      );
      if (isCurrent) _paintPunchShock(canvas, i, p);
    }
  }

  /// Double shock wave + speed line at the moment of explosion.
  void _paintPunchShock(Canvas canvas, int i, double p) {
    final k = p.clamp(0.0, 1.0);
    if (k >= 1) return;
    final fs = profile.fontSize;
    final cx = _cx(i);
    final cy = _cy(i);
    for (var r = 0; r < 2; r++) {
      final kk = (k - r * 0.26).clamp(0.0, 1.0);
      if (kk <= 0) continue;
      final rad = fs * (0.45 + 2.5 * _easeOutCubic(kk));
      canvas.drawCircle(
        Offset(cx, cy),
        rad,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.6, 3.2 * (1 - kk))
          ..color = currentColor.withValues(alpha: 0.42 * (1 - kk) * (1 - kk)),
      );
    }
    final a = (1 - k) * (1 - k) * 0.5;
    if (a <= 0.02) return;
    final paint = Paint()
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 0.5 + 2.0 * (1 - k)
      ..color = currentColor.withValues(alpha: a);
    for (var j = 0; j < 8; j++) {
      final ang = j * math.pi / 4 + 0.22;
      final c = math.cos(ang);
      final s = math.sin(ang);
      final r0 = fs * (0.65 + 1.7 * k);
      final r1 = r0 + fs * 0.55 * (1 - k);
      canvas.drawLine(
        Offset(cx + c * r0, cy + s * r0),
        Offset(cx + c * r1, cy + s * r1),
        paint,
      );
    }
  }

  // ── wave: water wave reflection ───────────────────────────────────────────────
  void _paintWave(
    Canvas canvas,
    Size size,
    ({int index, double fraction}) fill,
    int n,
  ) {
    final top = measured.lineTops.first;
    final bottom = measured.lineBottoms.last;
    final lineH = bottom - top;
    // The vertical rise and fall of each word: the phase is staggered with the word index ⇒ The entire sentence passes by like ripples on the water.
    double dyOf(int i) =>
        5.5 * math.sin(clock * 2.0 + i * 0.55) +
        1.6 * math.sin(clock * 1.1 + i * 0.2);
    double tiltOf(int i) => 0.02 * math.sin(clock * 1.6 + i * 0.5);

    // 1) Reflection: The entire line is mirrored below, and then a vertical gradient is used to eat up the far end (dstIn mask).
    // The reflection is close to the bottom of the line: gap is used for both "mirror origin translation" and "mask rectangular starting point".
    // The two places must be the same amount, otherwise the reflection will be cut off in half.
    final gap = profile.fontSize * 0.34;
    final mirrorTop = bottom + gap;
    final mirrorH = math.max(6.0, lineH);
    final mirrorRect = Rect.fromLTWH(0, mirrorTop, size.width, mirrorH);
    canvas.saveLayer(mirrorRect, Paint());
    canvas.save();
    canvas.translate(0, 2 * bottom + gap);
    canvas.scale(1.0, -1.0);
    for (var i = 0; i < n; i++) {
      _drawGlyph(
        canvas,
        i,
        color: _toneOf(i, fill),
        alpha: 0.5,
        dy: dyOf(i),
        scale: 0.94,
      );
    }
    canvas.restore();
    canvas.drawRect(
      mirrorRect,
      Paint()
        ..blendMode = BlendMode.dstIn
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.white.withValues(alpha: 0.85),
            Colors.white.withValues(alpha: 0.0),
          ],
        ).createShader(mirrorRect),
    );
    canvas.restore();

    // 2) Water surface ripples: Two horizontal thin lines of light on the upper edge of the reflection suggest the water surface.
    for (var k = 0; k < 2; k++) {
      final y = mirrorTop + 1.5 + k * 4.0;
      final w = size.width * (0.55 + 0.1 * k);
      final a = (0.10 - 0.03 * k) * (0.7 + 0.3 * math.sin(clock * 1.7 + k));
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH((size.width - w) / 2, y, w, 1.2),
          const Radius.circular(0.6),
        ),
        Paint()..color = playedColor.withValues(alpha: a.clamp(0.0, 1.0)),
      );
    }

    // 3) Main text: Ups and downs word by word + slight tilt, and the words sung have a glow.
    for (var i = 0; i < n; i++) {
      _drawGlyph(
        canvas,
        i,
        color: _toneOf(i, fill),
        alpha: _alphaOf(i, fill),
        glow: i == fill.index,
        dy: dyOf(i),
        rotZ: tiltOf(i),
        scale: i == fill.index
            ? 1.0 +
                  (charZoom - 1.0) *
                      math.sin(math.pi * fill.fraction.clamp(0.0, 1.0))
            : 1.0,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MotionLinePainter old) =>
      old.position != position ||
      old.clock != clock ||
      old.style != style ||
      old.profile.fontSize != profile.fontSize ||
      old.playedColor != playedColor ||
      old.currentColor != currentColor ||
      old.meteorEscapes != meteorEscapes ||
      !identical(old.meteorEscapeMs, meteorEscapeMs);
}

// ── Scan single line lyrics (reuse in mode 1 on the play page) ─────────────────────────────────

/// Scan single line lyrics word by word (reuse of the "single line display" mode on the play page).
///
/// Draw the same timeline and cropping as [LyricsViewWidget], but only draw the current line, and
/// press [style] to get the glow parameters (the font size is capped, suitable for compact
/// single-line slots).
class SingleLineLyricSweep extends StatefulWidget {
  final List<LyricLine> lyrics;
  final Duration position;
  final Color accentColor;
  final LyricAnimationStyle style;
  final bool isPlaying;

  const SingleLineLyricSweep({
    super.key,
    required this.lyrics,
    required this.position,
    required this.accentColor,
    this.style = LyricAnimationStyle.classic,
    this.isPlaying = true,
  });

  @override
  State<SingleLineLyricSweep> createState() => _SingleLineLyricSweepState();
}

class _SingleLineLyricSweepState extends State<SingleLineLyricSweep>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  late Duration _lastPos;
  late DateTime _lastWall;
  late Duration _lastRendered;
  _MeasuredLine? _measured;
  double _measuredWidth = -1;
  String _measuredSig = '';
  LyricLineTimeline? _timeline;

  // ── PV of single row slot / ECHO real-time special effect (triggered when each new word is sung) ────────────────
  final math.Random _fxRng = math.Random();
  final List<_PvSparkle> _fxSparkles = [];
  final List<_EchoFragment> _fxFragments = [];
  int _fxCharIndex = -1;
  DateTime? _fxLastFrame;
  final Map<String, _EchoPicture> _fxEchoPictures = {};
  String _fxEchoSig = '';

  // ── Mixed mode: Phrase-by-phrase style plan (one-time schedule, read-only for the entire song) ─────────────
  List<LyricAnimationStyle> _fxPlan = const [];
  String _fxPlanSig = '';

  /// Current line index/entry time/fade in progress: The lyrics fade in and move up slightly when
  /// changing lines, consistent with the transition feeling of PV "Special Effects → Whole
  /// Sentence" (240ms).
  int _lineIndex = -1;
  DateTime _lineEnteredAt = DateTime.now();
  double _enterT = 1;

  /// The number of wall clock seconds used for sentence-level movement
  /// (breathing/floating/swinging) is only accumulated when the tick is really advanced, and is
  /// still when paused. The list-side equivalent is `_LyricsViewWidgetState._pvClock`.
  double _fxClock = 0;
  DateTime? _fxFrameAt;

  bool _fxActive() => _fxSparkles.isNotEmpty || _fxFragments.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _lastPos = widget.position;
    _lastWall = DateTime.now();
    _lastRendered = widget.position;
    // ⚠️ Must be initialized here: use it to calculate the frame interval in _onTick. Previously, values were only assigned inside tick.
    // The first frame read is null ⇒ Null assertion throws exception ⇒ scheduleTick in Ticker._tick is skipped
    // ⇒ The ticker is permanently suspended. The performance is that after changing the style in the single-line mode, it "appears and disappears instantly / does not appear directly.
    // "Show lyrics" (_enterT may stop at 0 when paused, and the entire line will always be transparent).
    _fxFrameAt = DateTime.now();
    _ticker = Ticker(_onTick);
    _ticker.start();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  // ── Mixed mode: Sentence-by-sentence style (random one for each sentence, fixed for the whole song) ────────────────────

  /// The same strategy as the list view [_LyricsViewWidgetState._ensureMixedPlan]: only rearrange
  /// when the lyrics list changes to avoid rearrangement/font size jump caused by rerolling every
  /// line break.
  void _ensureFxPlan() {
    if (widget.style != LyricAnimationStyle.mixed) {
      if (_fxPlanSig.isNotEmpty) {
        _fxPlan = const [];
        _fxPlanSig = '';
      }
      return;
    }
    final lines = widget.lyrics;
    final sig = lines.isEmpty
        ? '0'
        : '${lines.length}|${lines.first.text}|${lines.last.text}';
    if (sig == _fxPlanSig) return;
    _fxPlanSig = sig;
    _fxPlan = buildMixedStylePlan(lines.length, _fxRng);
    // The font size may change sentence by sentence ⇒ Force the next measure to be retested.
    _measuredSig = '';
  }

  /// The actual style used by sentence [index] (only the blending mode differs from sentence to
  /// sentence).
  LyricAnimationStyle _styleForLine(int index) {
    if (widget.style != LyricAnimationStyle.mixed) return widget.style;
    if (index < 0 || index >= _fxPlan.length) return widget.style;
    return _fxPlan[index];
  }

  void _onTick(Duration elapsed) {
    if (!mounted || widget.lyrics.isEmpty) return;
    _ensureFxPlan();
    final pos = _interpolatedPosition();
    // Line break fade-in: When entering a new line, it starts to fade in for 240ms + move up.
    final idx = LyricParser.findCurrentLineIndex(widget.lyrics, pos);
    if (idx != _lineIndex) {
      _lineIndex = idx;
      _lineEnteredAt = DateTime.now();
      _enterT = 0;
    } else if (_enterT < 1) {
      final now = DateTime.now();
      final enteredMs = now.difference(_lineEnteredAt).inMilliseconds;
      _enterT = (enteredMs / 240).clamp(0, 1).toDouble();
    }
    // There is no need to redraw when paused and the progress remains unchanged; but PV/ECHO has unfinished special effects or line breaks and fade-ins.
    // Continue driving while it's not over yet.
    if (!widget.isPlaying &&
        pos == _lastRendered &&
        !_fxActive() &&
        _enterT >= 1) {
      return;
    }
    _lastRendered = pos;
    // A wall clock with sentence-level movement: it only advances during playback, and the entire sentence along with the movement stops when paused.
    if (widget.isPlaying) {
      final now = DateTime.now();
      final lastFrame = _fxFrameAt;
      if (lastFrame != null) {
        final stepSec = now.difference(lastFrame).inMicroseconds / 1e6;
        _fxClock += math.min(0.05, math.max(0.0, stepSec));
      }
      _fxFrameAt = now;
    }
    _updateFx(pos);
    setState(() {});
  }

  Duration _interpolatedPosition() {
    if (!widget.isPlaying) return widget.position;
    final elapsed = DateTime.now().difference(_lastWall);
    var est = _lastPos + elapsed;
    final idx = LyricParser.findCurrentLineIndex(
      widget.lyrics,
      widget.position,
    );
    if (idx >= 0 && idx < widget.lyrics.length) {
      final end = lineEndForIndex(widget.lyrics, idx);
      if (est > end) est = end;
    }
    if (est < _lastPos) est = _lastPos;
    return est;
  }

  @override
  void didUpdateWidget(covariant SingleLineLyricSweep oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.position != widget.position) {
      _lastPos = widget.position;
      _lastWall = DateTime.now();
    }
    // Cut songs: Clear the special effects and baseline of the previous song to avoid replaying according to the old row index.
    if (oldWidget.lyrics.length != widget.lyrics.length ||
        oldWidget.lyrics != widget.lyrics) {
      _fxCharIndex = -1;
      _fxSparkles.clear();
      _fxFragments.clear();
      // The first line of the new song also uses a line break and fade-in.
      _lineIndex = -1;
      _lineEnteredAt = DateTime.now();
      _enterT = 0;
    }
    // Switch styles: clear the residual special effects of the old style and force retest (mixed is interoperable with other styles)
    // The special effects family and font size may change at this time).
    if (oldWidget.style != widget.style) {
      _fxCharIndex = -1;
      _fxSparkles.clear();
      _fxFragments.clear();
      _measuredSig = '';
    }
  }

  /// The style of the current sentence (different sentences in mixed mode, the remaining styles are
  /// always [SingleLineLyricSweep.style]).
  LyricAnimationStyle get _currentStyle => _styleForLine(_lineIndex);

  _StyleProfile _profile() => _profileFor(_currentStyle);

  _StyleProfile _profileFor(LyricAnimationStyle style) {
    // Compact single row slot (44dp): different font sizes/glow/pop parameters according to style,
    // Consistent with the style language of LyricsViewWidget (classic no glow strong magnification/
    // Glow light amplification / giant screen large characters / PV extra thick + singing word flash point / echo fragments).
    // ⚠️ Must be based on the [style] branch passed in (not widget.style): each sentence in mixed mode
    // The style is given by a sentence-by-sentence plan. What is needed here is that share, otherwise all the sentences will be squeezed into the mixed bag.
    switch (style) {
      case LyricAnimationStyle.typewriter:
        return const _StyleProfile(
          fontSize: 16.0,
          lineHeight: 1.3,
          glowNear: 0.0,
          glowFar: 0.0,
          rowGap: 0,
          charZoom: 1.0,
          typewriter: true,
        );
      case LyricAnimationStyle.meteor:
        // Falling meteor: The single-line slot is short, and the font size is slightly reduced by one notch to leave room for the falling wake.
        return const _StyleProfile(
          fontSize: 17.5,
          lineHeight: 1.3,
          glowNear: 8.0,
          glowFar: 18.0,
          rowGap: 0,
          weight: FontWeight.w700,
          charZoom: 1.0,
        );
      case LyricAnimationStyle.pv:
        // PV: extra thick font weight + glow (playing and playing are given to the four-point flash point of the font, see _SingleLineFxPainter).
        return const _StyleProfile(
          fontSize: 17.5,
          lineHeight: 1.25,
          glowNear: 9.0,
          glowFar: 22.0,
          rowGap: 0,
          weight: FontWeight.w800,
        );
      case LyricAnimationStyle.echo:
        return const _StyleProfile(
          fontSize: 16.0,
          lineHeight: 1.3,
          glowNear: 0.0,
          glowFar: 0.0,
          rowGap: 0,
          charZoom: 1.14,
        );
      case LyricAnimationStyle.drop:
        return const _StyleProfile(
          fontSize: 17.5,
          lineHeight: 1.3,
          glowNear: 8.0,
          glowFar: 18.0,
          rowGap: 0,
          weight: FontWeight.w700,
          charZoom: 1.06,
        );
      case LyricAnimationStyle.burst:
        return const _StyleProfile(
          fontSize: 17.0,
          lineHeight: 1.3,
          glowNear: 8.0,
          glowFar: 18.0,
          rowGap: 0,
          weight: FontWeight.w700,
          charZoom: 1.06,
        );
      case LyricAnimationStyle.cube:
        return const _StyleProfile(
          fontSize: 17.5,
          lineHeight: 1.28,
          glowNear: 8.0,
          glowFar: 20.0,
          rowGap: 0,
          weight: FontWeight.w700,
          charZoom: 1.05,
        );
      case LyricAnimationStyle.punch:
        return const _StyleProfile(
          fontSize: 17.0,
          lineHeight: 1.3,
          glowNear: 8.0,
          glowFar: 20.0,
          rowGap: 0,
          weight: FontWeight.w700,
          charZoom: 1.0,
        );
      case LyricAnimationStyle.wave:
        return const _StyleProfile(
          fontSize: 17.5,
          lineHeight: 1.3,
          glowNear: 8.0,
          glowFar: 18.0,
          rowGap: 0,
          weight: FontWeight.w600,
          charZoom: 1.10,
        );
      case LyricAnimationStyle.classic:
        return const _StyleProfile(
          fontSize: 15.5,
          lineHeight: 1.3,
          glowNear: 0,
          glowFar: 0,
          rowGap: 0,
          charZoom: 1.30,
        );
      case LyricAnimationStyle.mixed:
        // The typesetting of the mixed mode itself: only as a guide (the plan is not generated / the index is out of bounds),
        // During normal rendering, each sentence will be parsed into a specific style in the pool.
        return const _StyleProfile(
          fontSize: 16.5,
          lineHeight: 1.3,
          glowNear: 6.0,
          glowFar: 14.0,
          rowGap: 0,
          charZoom: 1.18,
        );
    }
  }

  Color? get _unplayedOverride => PreferencesService.getLyricColorUnplayed();
  Color? get _currentOverride => PreferencesService.getLyricColorCurrent();
  Color? get _playedOverride => PreferencesService.getLyricColorPlayed();

  /// Not played (lyrics not sung), the default is white.
  Color get _baseColor => _unplayedOverride ?? kLyricColorUnplayedDefault;

  /// Played (lyrics that have been sung), green by default.
  Color get _playedColor => _playedOverride ?? kLyricColorPlayedDefault;

  /// Currently playing (the word being sung), the default is yellow-green.
  Color get _currentColor => _currentOverride ?? kLyricColorCurrentDefault;

  TextStyle _baseTextStyle(_StyleProfile p) => TextStyle(
    fontSize: p.fontSize,
    fontWeight: p.weight,
    color: _baseColor.withValues(alpha: 0.45),
    height: p.lineHeight,
  );

  TextStyle _highlightTextStyle(_StyleProfile p) {
    final shadows = p.glowFar > 0
        ? <Shadow>[
            Shadow(
              color: _playedColor.withValues(alpha: 0.5),
              blurRadius: p.glowNear,
            ),
            Shadow(
              color: _playedColor.withValues(alpha: 0.3),
              blurRadius: p.glowFar,
            ),
          ]
        : null;
    return TextStyle(
      fontSize: p.fontSize,
      fontWeight: p.weight,
      color: _playedColor,
      height: p.lineHeight,
      shadows: shadows,
    );
  }

  /// Current character style (playing the enlarged character): "currently playing" color + glow.
  TextStyle _currentTextStyle(_StyleProfile p) {
    final shadows = p.glowFar > 0
        ? <Shadow>[
            Shadow(
              color: _currentColor.withValues(alpha: 0.5),
              blurRadius: p.glowNear,
            ),
            Shadow(
              color: _currentColor.withValues(alpha: 0.3),
              blurRadius: p.glowFar,
            ),
          ]
        : null;
    return TextStyle(
      fontSize: p.fontSize,
      fontWeight: p.weight,
      color: _currentColor,
      height: p.lineHeight,
      shadows: shadows,
    );
  }

  // ──Current word painter cache ──────────────────────────────────────────
  final Map<String, TextPainter> _zoomGlyphCache = {};
  String _zoomGlyphSig = '';

  /// Glyph cache for literal redraw styles (meteor/drop~wave) (see [_MotionLinePainter]).
  final _GlyphTextCache _motionGlyphs = _GlyphTextCache();

  TextPainter _zoomGlyphPainter(String ch, _StyleProfile p) {
    final sig =
        '${p.fontSize}|${p.weight}|${_playedColor.toARGB32()}|${_currentColor.toARGB32()}';
    if (_zoomGlyphSig != sig) {
      _zoomGlyphCache.clear();
      _zoomGlyphSig = sig;
    }
    var tp = _zoomGlyphCache[ch];
    if (tp == null) {
      tp = TextPainter(
        text: TextSpan(text: ch, style: _currentTextStyle(p)),
        textDirection: TextDirection.ltr,
      )..layout();
      if (_zoomGlyphCache.length > 100) _zoomGlyphCache.clear();
      _zoomGlyphCache[ch] = tp;
    }
    return tp;
  }

  _MeasuredLine _measure(double maxWidth, LyricAnimationStyle style) {
    final p = _profileFor(style);
    final sig =
        '${_baseColor.toARGB32()}-${_playedColor.toARGB32()}-${_currentColor.toARGB32()}-${style.name}';
    final text = _timeline!.text;
    if (_measured != null &&
        _measuredSig == sig &&
        _measured!.text == text &&
        (_measuredWidth - maxWidth).abs() < 0.5) {
      return _measured!;
    }
    final base = TextPainter(
      text: TextSpan(text: text, style: _baseTextStyle(p)),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: math.max(1.0, maxWidth));
    final highlight = TextPainter(
      text: TextSpan(text: text, style: _highlightTextStyle(p)),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: math.max(1.0, maxWidth));

    final metrics = base.computeLineMetrics();
    final lineTops = <double>[0.0];
    final lineBottoms = <double>[metrics.first.height];
    final offsets = _timeline!.utf16BoundaryOffsets;
    final boundaries = <_Boundary>[];
    double lastX = 0;
    for (var i = 0; i < offsets.length; i++) {
      final off = offsets[i];
      // Non-zero-width selection (zero-width in this SDK returns an empty box, see main view _measureLine for details).
      if (i + 1 < offsets.length) {
        final boxes = base.getBoxesForSelection(
          TextSelection(baseOffset: off, extentOffset: offsets[i + 1]),
        );
        if (boxes.isNotEmpty) lastX = boxes.first.left;
      } else if (off > 0) {
        final boxes = base.getBoxesForSelection(
          TextSelection(baseOffset: offsets[i - 1], extentOffset: off),
        );
        if (boxes.isNotEmpty) lastX = boxes.last.right;
      }
      boundaries.add(_Boundary(lastX, 0));
    }

    // classic+sentence-by-sentence (no word-level timeline): the entire row of "currently playing" color painter, for row-level three states
    // Used for coloring (a single row slot only displays the current playing row, and it is always the current row → the current color of the entire row). the remaining
    // The style is not required - the current color is assumed by the current word play. sig contains the style name. Changing the style means retesting.
    TextPainter? lineCurrentPainter;
    if (widget.style == LyricAnimationStyle.classic &&
        !_timeline!.hasWordTimestamps) {
      lineCurrentPainter = TextPainter(
        text: TextSpan(text: text, style: _currentTextStyle(p)),
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: math.max(1.0, maxWidth));
    }

    final m = _MeasuredLine(
      text: text,
      colorSig: sig,
      base: base,
      highlight: highlight,
      currentLine: lineCurrentPainter,
      metrics: metrics,
      lineTops: lineTops,
      lineBottoms: lineBottoms,
      boundaries: boundaries,
      originX: math.max(0.0, (maxWidth - base.width) / 2),
    );
    _measured = m;
    _measuredSig = sig;
    _measuredWidth = maxWidth;
    return m;
  }

  // ── PV / ECHO Real-time effects (single row slot) ────────────────────────────────────

  /// When each new word is sung, a special effect will be triggered at its position (PV four-point
  /// flash point / ECHO hollow word fragment). When seek jumps, the scanned words will be
  /// complemented at once; when paused, only the existing special effects will end.
  void _updateFx(Duration pos) {
    final now = DateTime.now();
    final dt = _fxLastFrame == null
        ? 0.0
        : (now.difference(_fxLastFrame!).inMicroseconds / 1e6).clamp(0.0, 0.05);
    _fxLastFrame = now;

    for (final s in _fxSparkles) {
      s.age += dt;
    }
    _fxSparkles.removeWhere((s) => s.age >= _kPvSparkleLife);
    for (final f in _fxFragments) {
      f.pos += f.vel * dt;
      f.vel += Offset(math.sin(f.age * 2.2 + f.phase) * 26 * dt, -14 * dt);
      f.rot += f.rotVel * dt;
      f.age += dt;
    }
    _fxFragments.removeWhere((f) => f.age >= f.life);

    final timeline = _timeline;
    if (timeline == null || timeline.isEmpty) return;
    if (!widget.isPlaying) return;
    final fill = graphemeFillAt(timeline, pos);
    if (fill.index < 0) {
      // This line has not opened yet: Clear out the remaining special effects that may belong to the previous line.
      _fxCharIndex = -1;
      _fxSparkles.clear();
      _fxFragments.clear();
      return;
    }
    // Line feed/seek rollback: reset the baseline and clear the old line residual effects——
    // Flash points/shards in a single row slot only belong to the current playing row.
    if (fill.index < _fxCharIndex) {
      _fxCharIndex = fill.index;
      _fxSparkles.clear();
      _fxFragments.clear();
      return;
    }
    if (fill.index == _fxCharIndex) return;
    for (var i = math.max(0, _fxCharIndex); i < fill.index; i++) {
      if (i >= timeline.graphemes.length) break;
      final p = _fxGlyphPos(i);
      if (p == null) continue;
      // The mixed mode only runs the corresponding set according to the style drawn in the current sentence (see the calling schedule).
      final lineStyle = _styleForLine(_lineIndex);
      if (lineStyle == LyricAnimationStyle.pv) {
        if (_fxSparkles.length < 8) _fxSparkles.add(_PvSparkle(p));
      }
      if (lineStyle == LyricAnimationStyle.echo) {
        if (_fxFragments.length >= 28) _fxFragments.removeAt(0);
        _fxFragments.add(
          _EchoFragment(
            char: timeline.graphemes[i].char,
            pos: p,
            vel: Offset(
              (_fxRng.nextDouble() - 0.5) * 50,
              -30 - _fxRng.nextDouble() * 50,
            ),
            rot: (_fxRng.nextDouble() - 0.5) * 0.6,
            rotVel: (_fxRng.nextDouble() - 0.5) * 1.4,
            scale: 1.6 + _fxRng.nextDouble() * 1.2,
            life: 1.6 + _fxRng.nextDouble() * 3.0,
            phase: _fxRng.nextDouble() * math.pi * 2,
          ),
        );
      }
    }
    _fxCharIndex = fill.index;
  }

  /// The center point of the i-th word on the single-line CustomPaint canvas (for special effect
  /// positioning).
  Offset? _fxGlyphPos(int i) {
    final measured = _measured;
    if (measured == null || _timeline == null) return null;
    if (i < 0 || i + 1 >= measured.boundaries.length) return null;
    final b = measured.boundaries[i];
    final b2 = measured.boundaries[i + 1];
    // CustomPaint height = base.height + _kSingleLineCanvasPad, within the painter
    // dy = (size.height - base.height) / 2 = _kSingleLineCanvasPad / 2。
    final dy = _kSingleLineCanvasPad / 2;
    final cx = measured.originX + (b.x + b2.x) / 2;
    final cy =
        dy +
        measured.lineTops[b.line] +
        (measured.lineBottoms[b.line] - measured.lineTops[b.line]) / 2;
    return Offset(cx, cy);
  }

  /// Hollow text fragment rendering (stroked text Picture, bucket cache by character/font
  /// size/transparency).
  _EchoPicture _fxEchoPicture(String ch, double fontSize, double alpha) {
    final sizeBucket = (fontSize * 2).round() / 2;
    final bucket = _LyricsViewWidgetState._alphaBucket(alpha);
    final key = '$ch|$sizeBucket|$bucket';
    final sig = '${_playedColor.toARGB32()}';
    if (_fxEchoSig != sig) {
      _fxEchoPictures.clear();
      _fxEchoSig = sig;
    }
    final cached = _fxEchoPictures[key];
    if (cached != null) return cached;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final tp = TextPainter(
      text: TextSpan(
        text: ch,
        style: TextStyle(
          fontSize: sizeBucket,
          fontWeight: _profile().weight,
          foreground: Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = math.max(1.2, sizeBucket * 0.045)
            ..color = _playedColor.withValues(alpha: 0.55 * bucket),
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset.zero);
    final pic = _EchoPicture(recorder.endRecording(), tp.width, tp.height);
    if (_fxEchoPictures.length > 64) _fxEchoPictures.clear();
    _fxEchoPictures[key] = pic;
    return pic;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = math.max(1.0, constraints.maxWidth - _kHPadding * 2);
        _ensureFxPlan();
        final pos = _interpolatedPosition();
        final idx = LyricParser.findCurrentLineIndex(widget.lyrics, pos);
        LyricLineTimeline? timeline;
        if (idx >= 0 && idx < widget.lyrics.length) {
          timeline = buildLineTimeline(
            widget.lyrics[idx],
            lineEndForIndex(widget.lyrics, idx),
          );
        }
        _timeline = timeline;
        if (timeline == null || timeline.isEmpty) {
          return Center(
            child: Text(
              '♪',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: _baseColor.withValues(alpha: 0.45),
              ),
            ),
          );
        }
        final lineStyle = _styleForLine(idx);
        final measured = _measure(maxWidth, lineStyle);
        // The currently sung word is played and amplified (ordinary LRC equalization timeline also takes effect word by word).
        //
        // The classic diversion correction is consistent with the list view: when rows only have a sentence-by-sentence timeline, scan them sentence by sentence,
        // No fake verbatim play; only lines with real font-level timeline (A2) are played verbatim. Rest of styles
        // Keep the original behavior (mixed does not move).
        final p = _profileFor(lineStyle);
        final fill = graphemeFillAt(timeline, pos);
        final classicFakeWordLine =
            widget.style == LyricAnimationStyle.classic &&
            !timeline.hasWordTimestamps;
        var charZoom = 1.0;
        TextPainter? zoomGlyph;
        if (p.charZoom > 1.0 &&
            !classicFakeWordLine &&
            fill.index >= 0 &&
            fill.index < timeline.graphemes.length) {
          charZoom = p.charZoom;
          zoomGlyph = _zoomGlyphPainter(timeline.graphemes[fill.index].char, p);
        }
        final sweep = CustomPaint(
          // +_kSingleLineCanvasPad: Leave a margin above and below the current word being played that will not be clipped.
          size: Size(maxWidth, measured.base.height + _kSingleLineCanvasPad),
          // The word-by-word redrawing style also uses word-by-word redrawing in single-line slots (the same implementation as the list view).
          // Otherwise, switching to these styles in single-row mode will return to the old look and feel of "whole row + Transform".
          painter: _isMotionStyle(lineStyle)
              ? _MotionLinePainter(
                  measured: measured,
                  profile: p,
                  style: lineStyle,
                  timeline: timeline,
                  position: pos,
                  clock: _fxClock,
                  baseColor: _baseColor,
                  playedColor: _playedColor,
                  currentColor: _currentColor,
                  glyphs: _motionGlyphs,
                  charZoom: p.charZoom,
                )
              : _SweepPainter(
                  base: measured.base,
                  highlight: measured.highlight,
                  metrics: measured.metrics,
                  lineTops: measured.lineTops,
                  lineBottoms: measured.lineBottoms,
                  boundaries: measured.boundaries,
                  timeline: timeline,
                  position: pos,
                  charZoom: charZoom,
                  zoomGlyph: zoomGlyph,
                  originX: measured.originX,
                  typewriter: p.typewriter,
                  cursorColor: _currentColor,
                  // classic+sentence-by-sentence: The single-line slot only displays the current playing line, and the entire line
                  // "Currently playing" color (row-level three-state coloring, the same set of semantics as the list view).
                  lineStatePainter: classicFakeWordLine
                      ? (measured.currentLine ?? measured.highlight)
                      : null,
                ),
        );
        // PV / ECHO: The real-time special effects of singing words are laid on top of the lyrics (the same level as the main view).
        // Line break fade in + slight shift up: Transition from nothing to something, rather than a hard cut across the entire line.
        Widget textLayer = sweep;
        if (_enterT < 1) {
          // Lower limit 0.15: The line feed fade-in itself is only 240ms, and the difference is not visible normally; but if the ticker
          // If it stops for any reason (such as the null assertion of the first frame of the previous version), _enterT will always stop at 0.
          // The entire line is completely transparent - there is a layer here, and the lyrics will never be "directly hidden".
          textLayer = Opacity(
            opacity: math.max(0.15, _enterT),
            child: Transform.translate(
              offset: Offset(0, 6 * (1 - _enterT)),
              child: sweep,
            ),
          );
        }
        if (widget.style != LyricAnimationStyle.pv &&
            widget.style != LyricAnimationStyle.echo &&
            widget.style != LyricAnimationStyle.mixed) {
          return textLayer;
        }
        // The special effects layer breaks through the single row slot upward (negative top + Clip.none): the four-point flash point of the singing word and
        // The hollow text fragment can be displayed through the cover card above, rather than being cut into the 44dp slot.
        return Stack(
          clipBehavior: Clip.none,
          children: [
            textLayer,
            Positioned(
              left: 0,
              right: 0,
              top: -_kSingleLineFxCross,
              height:
                  measured.base.height +
                  _kSingleLineCanvasPad +
                  _kSingleLineFxCross,
              child: IgnorePointer(
                child: CustomPaint(painter: _SingleLineFxPainter(this)),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// PV of a single line of lyrics / ECHO real-time special effects layer (layed on top of the swept
/// lyrics): PV = four-ray flash point of the sung words; ECHO = floating hollow word fragments
/// exploded by the sung words; Mixing mode = whichever set is drawn for the current sentence (first
/// the fragments, then the flash points, and the flash points are pressed on the top layer).
class _SingleLineFxPainter extends CustomPainter {
  final _SingleLineLyricSweepState state;
  const _SingleLineFxPainter(this.state);

  @override
  void paint(Canvas canvas, Size size) {
    // The effect canvas is extended upward by _kSingleLineFxCross (negative top Positioned): its origin
    // Located at the cross above the top of the slot. First move the coordinate system back to the top of the slot, _fxGlyphPos, etc.
    // The slot coordinates can be used as they are; the out-of-bounds parts are naturally drawn into the cover card area above.
    canvas.translate(0, _kSingleLineFxCross);
    // Mixed mode: Determine which set to draw based on the style drawn in the current sentence (it will not be mixed itself here).
    final style = state._styleForLine(state._lineIndex);
    if (style == LyricAnimationStyle.echo) {
      for (final f in state._fxFragments) {
        final k = f.age / f.life;
        final alpha = (1 - k) * (1 - k);
        if (alpha <= 0.02) continue;
        final pic = state._fxEchoPicture(
          f.char,
          state._profile().fontSize * f.scale,
          alpha * 0.85,
        );
        canvas.save();
        canvas.translate(f.pos.dx, f.pos.dy);
        canvas.rotate(f.rot);
        canvas.scale(1.0 - 0.3 * k);
        canvas.translate(-pic.width / 2, -pic.height / 2);
        canvas.drawPicture(pic.picture);
        canvas.restore();
      }
    }
    if (style == LyricAnimationStyle.pv) {
      final grow = 9.0;
      final base = 5.0;
      for (final s in state._fxSparkles) {
        final k = s.age / _kPvSparkleLife;
        final r = base + grow * k;
        final a = (1 - k).clamp(0.0, 1.0);
        if (a <= 0.02) continue;
        _drawPvStar(canvas, s.pos, r, a, state._currentColor);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SingleLineFxPainter old) => true;
}
