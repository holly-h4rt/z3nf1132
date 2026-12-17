import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'webdav_debug_log.dart';
import 'build_trigger_counter.dart';

/// Click Delayed Forensic Probe (Added on 2026-11-27).
///
/// ## Questions to answer
///
/// Users reported that "any button has to be clicked twice before it triggers." There are two
/// completely different causes, and the practices are also completely different:
///
/// * **(A) The click was swallowed** - the callback ** was not executed at all **. It may come from defeat in the gesture arena,
/// The control is reconstructed and destroyed between pressing and lifting, or a transparent barrier eats the event.
/// * **(B) Click late** - the callback **executed**, but was queued behind hundreds of IO callbacks,
/// It ran a few hundred milliseconds later; at this time, the interface had not changed yet, and the user just saw "no response when clicking".
/// So I clicked it again - the second time it "took effect" because the status was ready, so it appeared as "clicking twice".
///
/// It is impossible to distinguish by just looking at the phenomenon, and the data must be measured
/// on a real machine. This probe provides three signals:
///
/// 1. **Input event queuing delay** (global): The wall clock interval of the framework processing down→up, minus the system recorded
/// Press duration. The difference is the time the up event waits in the queue ⇒ Direct proof (B).
/// 2. **Click callback delay/click not taking effect** (control level): Each slot in the bottom column reports the time when pressed.
/// Self-report the arrival time in the `onTap` callback. There is no callback when pressed ⇒ (A); there is callback but very slow ⇒ (B).
/// 3. **Frame Drop**: build/layout/raster takes more time than the threshold, explaining "why it is slow".
/// Among them, **vsync waiting** (buildStart − vsyncStart) is "how long the main thread has been blocked"
/// Direct quantification value - `Frame drop 1812ms (build 0ms, raster 19ms)` appears in the real machine log,
/// build/raster are all 0, indicating that those 1.8 seconds are not in Flutter's build/raster at all,
/// Instead, the entire main thread is occupied by other things (the touch and IME keys are all queued during that time).
/// It also comes with **reconstruction source count** to distinguish between "triggered by provider notification" and "triggered by scrolling/animation".
///
/// ## Constraints
///
/// * Go to [WebdavDebugLog.logAlways] (not controlled by the diagnostic switch) - evidence can also be obtained by ordinary distribution,
/// Same as [UiStallWatchdog]: the diagnostic log switch is turned off in the official version, otherwise this clue will never be obtained.
/// * **Strict frequency limit**: Maximum one per [reportInterval] per category. The probe must not become a new source of lag on its own.
/// * ⚠️ The disk write is already **asynchronous** (see the buffer description of [WebdavDebugLog]): the old implementation is synchronous writing
/// FUSE External storage, **the probe itself will block the main thread for hundreds of milliseconds** (that time in the real machine log
/// "Main thread blocked for 1724ms" is immediately after the line "Probe starts v3" is written synchronously).
/// * Does not contain any sensitive strings: only time consumption, slot subscript, and coordinates.
class TapLatencyProbe {
  TapLatencyProbe._();

  /// The pointer event waits in the queue for more than this value ⇒ Make a note of "Input event
  /// queue".
  static const Duration inputLagThreshold = Duration(milliseconds: 150);

  /// The control's "press → onTap callback" takes longer than this value ⇒ Record a "click callback
  /// late". /// The control's "press → onTap callback" takes longer than this value ⇒ Record a
  /// "click callback late".
  static const Duration tapCallbackThreshold = Duration(milliseconds: 250);

  /// Determine the upper limit of the press duration for "this press should have been a click"
  /// (anything beyond that means long press/drag, not a click).
  static const Duration tapLikeMaxDuration = Duration(milliseconds: 500);

  /// Determine the maximum displacement of "this press should have been a click" (exceeding it
  /// means dragging).
  static const double tapLikeMaxMove = 24.0;

  /// If there is no callback after a long time after pressing, it will be judged that "this click
  /// did not take effect".
  static const int _tapMissingTimeoutMs = 800;
  static const Duration tapMissingTimeout = Duration(
    milliseconds: _tapMissingTimeoutMs,
  );

  /// If the total time of a single frame exceeds this value ⇒ record a "dropped frame" (16.7ms at
  /// 60fps, 32ms means a dropped frame).
  static const Duration frameThreshold = Duration(milliseconds: 32);

  /// Minimum interval between similar logs.
  static const Duration reportInterval = Duration(seconds: 3);

  /// The upper limit of the number of pointers pressed at the same time: prevents the record table
  /// from growing indefinitely under abnormal circumstances.
  static const int _maxTrackedPointers = 16;

  static bool _started = false;

  /// Monotonic clock (not affected by changing system time/deep sleep/setting time).
  static final Stopwatch _clock = Stopwatch()..start();

  /// The pointer being pressed.
  static final Map<int, _PointerRecord> _pointers = <int, _PointerRecord>{};

  /// Control level: The self-report record of the latest "press".
  static _ControlTap? _controlTap;

  static int _lastInputLagReportUs = -1000000;
  static int _lastTapLateReportUs = -1000000;
  static int _lastTapMissingReportUs = -1000000;
  static int _lastFrameReportUs = -1000000;

  /// Start the probe and call it repeatedly without side effects.
  ///
  /// Must be called after [WidgetsFlutterBinding.ensureInitialized].
  static void start() {
    if (_started) return;
    _started = true;
    // Global routing: Get **all** pointer events (earlier than any control hit test).
    GestureBinding.instance.pointerRouter.addGlobalRoute(_handlePointerEvent);
    // Frame consumption: only called back when the frame is actually out.
    SchedulerBinding.instance.addTimingsCallback(_handleFrameTimings);
    // Main thread blocking probe (see [_startHeartbeat]).
    _startHeartbeat();
    // Front and back state: used to exclude "background duration" from main thread blocking (see [onLifecycle]).
    WidgetsBinding.instance.addObserver(_ProbeLifecycleObserver());
    // Startup tag: Make "which package generated this log" visible at a glance.
    // ⚠️ Very important: During the investigation, there was a situation where "the log comes from another phone/old package".
    // A big circle in vain. As long as there is this line in the next log, it means that the probe is running.
    WebdavDebugLog.logAlways('[tap] Probe startup v3 (including vsync waiting/Δreconstruction/main thread blocking/media index)');
  }

  // ── Main thread blocking detector ───────────────────────────────────────────

  /// Heartbeat period (milliseconds).
  static const int _heartbeatPeriodMs = 200;

  /// The heartbeat delay exceeds this value ⇒ It is considered that the UI isolate is occupied by
  /// the entire segment.
  static const int _heartbeatLateThresholdMs = 300;

  static Timer? _heartbeatTimer;
  static int _lastHeartbeatUs = 0;

  /// Whether it is currently in the foreground.
  ///
  /// During the background period, the Dart timer will be suspended ⇒ When returning to the
  /// foreground, the heartbeat will be "late" for a few seconds or even tens of seconds - that is
  /// the **background duration**, not the main thread blocking. I have encountered this pitfall in
  /// actual testing: `Main thread blocked 13660ms` once appeared in the log. In fact, the application stopped for
  /// 13.6 seconds when it switched to the background, and was misjudged as blocked when it returned
  /// to the foreground (the `Back to the Foreground` mark at the same time happened to be right). ⇒ It is necessary
  /// to track the front and backend status and **recalibrate the heartbeat baseline** when
  /// returning to the foreground.
  static bool _isForeground = true;

  /// Called by [_ProbeLifecycleObserver]: application front and back state changes.
  static void onLifecycle(AppLifecycleState state) {
    _isForeground = state == AppLifecycleState.resumed;
    // Recalibrate the baseline: Subtract the "accumulated time during the background period" from the next measurement.
    _lastHeartbeatUs = _clock.elapsedMicroseconds;
    // ⚠️ **The pressed pointer record must be cleared** (Corrected on 2026-11-28).
    // When switching to the background, there may be a "press" without a corresponding "raise" (the gesture is cut off by the system), and that record will
    // It remains in the table; next time you return to the foreground, Android will reuse the same pointer id (starting from 0).
    // So the "raise" of the new gesture will match the old record ⇒ The calculated pressing duration is **negative**
    // (Real machine log actual measurement `press -1606571ms`), the queue delay then becomes pure noise.
    if (!_isForeground) {
      _pointers.clear();
    }
  }

  /// Use a timer heartbeat to measure how long the UI isolate is occupied.
  ///
  /// ## Why is it needed?
  ///
  /// `vsync wait` can tell us "the main thread was blocked for 1.7 seconds", but who did it for those
  /// 1.7 seconds, the frame log cannot tell; and [SlowOp] can only cover our own code, but cannot
  /// cover third-party plug-ins (platform channel callbacks of photo_manager / on_audio_query,
  /// etc.).
  ///
  /// The timer heartbeat is **universal**: as long as the UI isolate is occupied by anything, the
  /// heartbeat will be late this time, and how late it is is how long it has been occupied. It
  /// cannot detect "who", but it can prove that "something is occupying", and it corroborates with
  /// [SlowOp]'s roll call.
  ///
  /// Note: The timer itself is on the **main isolate**, and the timer when the isolate is occupied
  /// will not be lost, but will be late - this is the quantity we want to measure.
  static void _startHeartbeat() {
    _lastHeartbeatUs = _clock.elapsedMicroseconds;
    _heartbeatTimer ??= Timer.periodic(
      const Duration(milliseconds: _heartbeatPeriodMs),
      (_) {
        final nowUs = _clock.elapsedMicroseconds;
        final expectedUs = _lastHeartbeatUs + _heartbeatPeriodMs * 1000;
        _lastHeartbeatUs = nowUs;
        // The background period is not measured (the timer is suspended, and the late amount is the background duration, not blocking).
        if (!_isForeground) return;
        final lateUs = nowUs - expectedUs;
        if (lateUs < _heartbeatLateThresholdMs * 1000) return;
        // Frequency limiting: A long blockage will cause the heartbeat to be late continuously, and only the first one will be remembered.
        if (nowUs - _lastHeartbeatReportUs < reportInterval.inMicroseconds) {
          return;
        }
        _lastHeartbeatReportUs = nowUs;
        WebdavDebugLog.logAlways(
          '[tap] Main thread blocked ${(lateUs / 1000).round()}ms'
          '(UI isolate is occupied by the entire section, and all touches/keys are queued during this period)',
        );
      },
    );
  }

  static int _lastHeartbeatReportUs = -1000000;

  /// Control-level self-report: **press received**.
  ///
  /// Called by "point everywhere" controls (such as bottom bar slots), [event] is used to align
  /// with the global pointer record.
  static void markControlDown(PointerDownEvent event, int slot) {
    _controlTap = _ControlTap(
      pointer: event.pointer,
      slot: slot,
      atUs: _clock.elapsedMicroseconds,
      fired: false,
    );
  }

  /// Control-level self-report: **onTap callback is really executed**.
  static void markControlTap(int slot) {
    final tap = _controlTap;
    if (tap == null) return;
    if (tap.fired) return;
    tap.fired = true;
    // Late callbacks will no longer participate in the "not effective" determination.
    if (identical(_controlTap, tap)) _controlTap = null;

    final lateUs = _clock.elapsedMicroseconds - tap.atUs;
    if (lateUs < tapCallbackThreshold.inMicroseconds) return;
    final nowUs = _clock.elapsedMicroseconds;
    if (nowUs - _lastTapLateReportUs < reportInterval.inMicroseconds) return;
    _lastTapLateReportUs = nowUs;
    WebdavDebugLog.logAlways(
      '[tap] Click callback late ${(lateUs / 1000).round()}ms (slot=${tap.slot})',
    );
  }

  // ── Global pointer events ─────────────────────────────────────────────────

  static void _handlePointerEvent(PointerEvent event) {
    if (event is PointerDownEvent) {
      if (_pointers.length >= _maxTrackedPointers) _pointers.clear();
      final receiptUs = _clock.elapsedMicroseconds;
      final gestureSeq = ++_gestureSeq;
      final hitTest = _describeHitTest(event.position);
      WebdavDebugLog.logAlways(
        '[tap] pointer#$gestureSeq DOWN kind=${event.kind.name}'
        'buttons=${event.buttons} synthesized=${event.synthesized} $hitTest',
      );
      _pointers[event.pointer] = _PointerRecord(
        osTime: event.timeStamp,
        fwAtUs: receiptUs,
        position: event.position,
        countersAtDown: BuildTriggerCounter.snapshot(),
        gestureSeq: gestureSeq,
        hitTest: hitTest,
      );
      // ⚠️ Long press to collect evidence (newly added in the eleventh round on 2026-11-28).
      //
      // The probe originally only counted the lifting of "≤500ms and displacement ≤24px", **long press gesture was discarded in its entirety** ——
      // There is neither maximum displacement nor duration ⇒ When the user reports "No response after long press",
      // The probe can't see anything, and it's completely impossible to tell whether it's "the user didn't hold it down" or "the app didn't recognize it".
      //
      // Here, Flutter’s long press judgment conditions are reproduced **independently** on the probe side.
      // (Press and hold ≥450ms and displacement < kTouchSlop), as long as the condition is met, one record will be recorded.
      // So the two lines in the next log can be compared:
      // * The probe recorded "long press condition achieved", but there is no long press callback log on the App side
      // ⇒ **App’s long press recognizer has been rejected** (displacement exceeds slop/lost in the arena/callback not connected);
      // * The probe did not remember ⇒ The user did not hold it down for that long (or the event did not enter the App).
      _armLongPressCheck(event.pointer);
      return;
    }
    if (event is PointerMoveEvent) {
      _pointers[event.pointer]?.move(event.position);
      return;
    }
    if (event is PointerUpEvent || event is PointerCancelEvent) {
      final rec = _pointers.remove(event.pointer);
      if (rec == null) return;
      _onPointerUp(event, rec);
    }
  }

  // ──Long press to collect evidence────────────────────────────────────────────────────

  /// Flutter's long press dead line is 500ms (`kLongPressTimeout`), and the displacement tolerance
  /// is `kTouchSlop` (18 logical pixels).
  ///
  /// The probe uses a slightly smaller threshold (450ms) to determine that "the user is indeed
  /// long-pressing" and prints out the **actual maximum displacement** - once the displacement
  /// exceeds 18px, it can be directly determined that "the long-press is rejected by slop" instead
  /// of "the App does not implement long-pressing at all".
  static const Duration _longPressProbeDelay = Duration(milliseconds: 450);

  /// Displacement tolerance threshold.
  ///
  /// ⚠️ Must be consistent with the actual value of the App: This project uses [GestureSlopScope]
  /// to globally relax `MediaQuery.gestureSettings.touchSlop` to **24px** (the low-end machine
  /// platform only gives 8px, long press and hold to cancel it with a slight shake of the finger).
  /// ⇒ If the probe is still judged by 18px, the log will **falsely report** "the frame will reject
  /// the long press".
  static const double _longPressSlopTolerance = 24.0;

  /// Long press to determine the timer (save by pointer id).
  static final Map<int, Timer> _longPressTimers = <int, Timer>{};

  /// The sequence number of all gestures (number of presses).
  static int _gestureSeq = 0;

  /// **Hit Test Chain** (who the finger is pressing on at the moment of pressing).
  ///
  /// ## Why is it needed (2026-11-28 End of the eleventh round)
  ///
  /// "Long press all without response" found the last step and still can't make a conclusion:
  /// * The probe side determines "press and hold for 808ms, displacement 3.8px" ⇒ long press condition **completely achieved**;
  /// * The framework source code also confirms: the dead line timer starts when the pointer is down, and the displacement does not exceed slop.
  /// ⇒ `onLongPressStart` **should** trigger at 500ms;
  /// * But there is **nothing** in the long press callback log on the App side.
  ///
  /// ⇒ The only remaining possibility: **The finger did not rest on the control with "long press
  /// recognizer" at all**. However, `debugCreator` (the official check entry for RenderObject →
  /// Widget) is only assigned in the debug build (it is `assert(() { renderObject.debugCreator =...
  /// })` in the framework source code), and the control type cannot be obtained in the official
  /// package.
  ///
  /// ⇒ Use the criterion of **no control type required** instead: the actual semantic callback of
  /// `RenderSemanticsGestureHandler` in the statistical hit path.
  ///
  /// `GestureDetector` / `InkWell` / `InkResponse` internally go to `RawGestureDetector` ⇒
  /// `RenderSemanticsGestureHandler` will appear on the rendering tree, but whether it has the
  /// ability to long press must see whether the callbacks such as `onLongPress` are not empty.
  /// Merely counting the number of rendering objects will misjudge the inner InkWell, which only
  /// has click capabilities, as "the long press recognizer has been hit"; `click=N long press=N drag=N` is the
  /// evidence of whether the corresponding recognizer is in the hit path.
  ///
  /// At the same time, the number of `RenderPointerListener` is output (each
  /// `Listener`/`GestureDetector` will have one), which is used to count "how many layers of
  /// gesture controls are stacked" to facilitate the distinction between "pressing on the
  /// classification card (outer GestureDetector + InkWell + LiquidPressable)" or "pressing
  /// elsewhere".
  static String _describeHitTest(Offset globalPosition) {
    try {
      final Iterable<RenderView> views = RendererBinding.instance.renderViews;
      if (views.isEmpty) return 'hit = no view';
      final HitTestResult result = HitTestResult();
      views.first.hitTest(result, position: globalPosition);
      int listeners = 0;
      int semantics = 0;
      int tapHandlers = 0;
      int longPressHandlers = 0;
      int dragHandlers = 0;
      final List<String> path = <String>[];
      // ⚠️ `HitTestResult.path` is ordered **from most specific to most broad**
      // (Framework documentation: The first entry in the path is the most specific,
      //  typically the one at the leaf of tree being hit tested）。
      // ⇒ The first entry is "the rendering object that the finger actually presses" (the end).
      //
      // ⚠️⚠️ 2026-11-28 Fifteenth round of correction: **Count must cover the entire path**.
      //
      // The implementation of the fourteenth round is directly `break` when `path.length >= 14`, so
      // `listeners` / `semantics` The two counts only count the first 14 items——
      // The outer `GestureDetector` and `LiquidPressable` entries are often ranked
      // Item 15 onwards ⇒ **count truncated**, "gesture recognizer layer=0" is a **false negative**.
      //
      // ⇒ Now: counting traverses **all** entries; only "printing path string" is limited,
      // And when it is limited, it is clearly marked with `...`, indicating that there is more content behind it.
      for (final HitTestEntry entry in result.path) {
        final String t = entry.target.runtimeType.toString();
        if (t == 'RenderPointerListener') {
          listeners++;
        } else if (t == 'RenderSemanticsGestureHandler') {
          semantics++;
          final target = entry.target;
          if (target is RenderSemanticsGestureHandler) {
            if (target.onTap != null) tapHandlers++;
            if (target.onLongPress != null) longPressHandlers++;
            if (target.onHorizontalDragUpdate != null ||
                target.onVerticalDragUpdate != null) {
              dragHandlers++;
            }
          }
        }
        // Complete path (removal of adjacent names with the same name) - This is the key evidence to determine whether the gesture control is in the path or not.
        if (path.isEmpty || path.last != t) {
          path.add(t);
        }
      }
      final bool truncated = path.length > _hitTestPathPrintLimit;
      final List<String> shown = truncated
          ? path.sublist(0, _hitTestPathPrintLimit)
          : path;
      return 'Hit pointer layer=$listeners Semantic gesture layer=$semantics'
          'Click=$tapHandlers Long press=$longPressHandlers Drag=$dragHandlers'
          'path=${shown.join('>')}${truncated ? '>…' : ''}';
    } catch (e) {
      return 'Hit=Detection failed($e)';
    }
  }

  /// The maximum number of entries in the path to be printed.
  ///
  /// ⚠️ This upper limit **only affects printing** and does not affect the above count (the count
  /// traverses the entire path). The fourteenth round mixes the two, causing the count to be
  /// distorted (see the comments on [_describeHitTest]).
  static const int _hitTestPathPrintLimit = 28;

  /// Hang a long press judgment timer when "pressed".
  ///
  /// It is **completely independent** from the App's own long press recognizer: even if the App's
  /// recognizer is rejected, this timer will still sound ⇒ So the two logs can be compared to
  /// completely separate "the user did not hold down" and "the App recognized but did not respond".
  static void _armLongPressCheck(int pointer) {
    _longPressTimers.remove(pointer)?.cancel();
    _longPressTimers[pointer] = Timer(_longPressProbeDelay, () {
      _longPressTimers.remove(pointer);
      final rec = _pointers[pointer];
      if (rec == null) return; // The finger has been raised
      final moved = rec.maxMoveFromStart;
      WebdavDebugLog.logAlways(
        '[tap] Long press condition #${rec.gestureSeq} Probe judgment: Pressed and held'
        '${_longPressProbeDelay.inMilliseconds}ms '
        'Maximum displacement ${moved.toStringAsFixed(1)}px'
        '${moved > _longPressSlopTolerance ? 'displacement > slop ⇒ the framework must reject the long press' : 'displacement within slop ⇒ the app should have received the long press'} '
        '${rec.hitTest}',
      );
    });
  }

  /// Reports the relative queuing delay of input events in the framework queue.
  ///
  /// The absolute delay relies on cross-clock domain conversion, and it will drift with deep sleep
  /// on the real machine and stop output.
  ///
  /// If the main thread is blocked before down, down/up may be queued together, which is a relative
  /// delay blind spot.
  static void _onPointerUp(PointerEvent event, _PointerRecord rec) {
    // Long press judgment timer: finger has been raised ⇒ Cancel.
    _longPressTimers.remove(event.pointer)?.cancel();

    // ① Event queuing delay: The wall clock interval of the framework processing down→up, minus the pressing duration recorded by the system.
    //
    // ⚠️ The system pressing duration may be **negative** (corrected on 2026-11-28): when "lift" matches a
    // Old "press" records (the gesture is cut off when switching to the background, and the pointer id is reused by the system),
    // `up.timeStamp − down.timeStamp` will calculate a negative number, turning the queue delay into pure noise
    // (Real machine log actual measurement `press -1606571ms` / `input event queued 1607077ms`).
    // ⇒ Negative values are always regarded as "record failure", and the pressing duration of the **frame side** is used instead, and the queue delay judgment is skipped.
    final osGapUs = (event.timeStamp - rec.osTime).inMicroseconds;
    final fwGapUs = _clock.elapsedMicroseconds - rec.fwAtUs;
    if (osGapUs >= 0) {
      final lagUs = fwGapUs - osGapUs;
      if (lagUs >= inputLagThreshold.inMicroseconds) {
        final nowUs = _clock.elapsedMicroseconds;
        if (nowUs - _lastInputLagReportUs >= reportInterval.inMicroseconds) {
          _lastInputLagReportUs = nowUs;
          WebdavDebugLog.logAlways(
            '[tap] Input event queue ${(lagUs / 1000).round()}ms'
            '(System press ${(osGapUs / 1000).round()}ms → frame processing interval ${(fwGapUs / 1000).round()}ms)',
          );
        }
      }
    }

    // ③ **Universal click forensics** (newly added on 2026-11-28): Covers **all** controls, not just the bottom bar.
    //
    // ## Why must this be added?
    //
    // Previously, only the bottom column slot self-reported "press → onTap", and the coverage was too narrow: the user clicked on the category page
    // Document/Video/Picture/Audio, click on the folder on the browse page, **press keys on the soft keyboard**,
    // None of these go past the bottom bar ⇒ the probe is **completely blind** to them.
    //
    // In the latest real machine log, there is **one** during the user reappearance period `Click did not take effect` / `Click callback was late` /
    // `input delay` / `input event queuing` None - the part of the click that says "no response"
    // Not seen at all by existing probes.
    //
    // ## This log can distinguish three completely different types of "no response"
    //
    // Record a line for each "like click" lift, and look back after 400ms to see if anything happened during this period.
    // provider notification/page rebuild:
    //
    // * **Δ is all 0** ⇒ The click reaches the frame, but **no business code responds to it**
    // ⇒ The event is swallowed by the App itself (the gesture arena is lost / the control is rebuilt and destroyed before being raised /
    // The hit test fell on another control) ⇒ **Behavioral problem**, you need to check the code;
    // * **Δ is not 0** ⇒ The business code ** was indeed executed **, but the visible effect did not appear.
    // ⇒ Status/rendering issues (updates are overwritten, pages are immediately offset, effects do not run);
    // * At the same time, print the "interval since the last click" to match the user's click rhythm with the failure mode.
    // (For example: failure with interval <1s, success with >1s ⇒ is throttling/guarding;
    // or odd-even alternation ⇒ is pairing semantics/element substitution).
    final moved = rec.maxMoveFromStart;
    // Pressing duration: The system may give a negative value (the record is invalid). In this case, the frame side duration is used instead.
    final pressUs = osGapUs >= 0 ? osGapUs : fwGapUs;

    // ③ Record a long press gesture **separately** (newly added in the eleventh round on 2026-11-28).
    //
    // The probe originally only counted the lifting of "≤500ms and displacement ≤24px" - **long press gesture was discarded in its entirety**,
    // Not even the maximum displacement was left. So when the user reported "No response to all long presses",
    // The probe **sees nothing** and cannot distinguish between "the user did not hold down" and "the app did not recognize".
    //
    // This article gives three key quantities of long press: total duration, maximum displacement, and MOVE times.
    // Among them, the "maximum displacement" can directly determine whether Flutter's long press will be rejected:
    // `LongPressGestureRecognizer`'s `preAcceptSlopTolerance` defaults to
    // `kTouchSlop` (18 logical pixels), **The displacement exceeds it before expiration ⇒ Long press is directly rejected**.
    if (pressUs >= _longPressProbeDelay.inMicroseconds) {
      WebdavDebugLog.logAlways(
        '[tap] Long press gesture#${rec.gestureSeq} Press ${(pressUs / 1000).round()}ms'
        'Maximum displacement ${moved.toStringAsFixed(1)}px Move ${rec.moveCount} times'
        '${moved > _longPressSlopTolerance ? 'displacement > slop(${_longPressSlopTolerance.toStringAsFixed(0)}px) ⇒ the framework must reject the long press' : 'displacement within slop ⇒ the app should have received the long press'} '
        'end=${event is PointerCancelEvent ? 'CANCEL' : 'UP'}'
        '${rec.hitTest}',
      );
    }

    if (pressUs <= tapLikeMaxDuration.inMicroseconds &&
        moved <= tapLikeMaxMove) {
      _reportGlobalTap(event, rec, pressUs, moved);
    }

    // ② "Click does not take effect" judgment: This gesture looks like a click, but the corresponding onTap callback does not come.
    final tap = _controlTap;
    if (tap == null || tap.pointer != event.pointer || tap.fired) return;
    if (pressUs > tapLikeMaxDuration.inMicroseconds) return;
    if (moved > tapLikeMaxMove) return;
    // Wait a short while: If the callback arrives before then, it means it is just slow, not ineffective.
    Timer(Duration(milliseconds: _tapMissingTimeoutMs), () {
      final current = _controlTap;
      if (current == null || current.fired || current.pointer != tap.pointer) {
        return;
      }
      final nowUs = _clock.elapsedMicroseconds;
      if (nowUs - _lastTapMissingReportUs < reportInterval.inMicroseconds)
        return;
      _lastTapMissingReportUs = nowUs;
      WebdavDebugLog.logAlways(
        '[tap] Click does not take effect: there is still no onTap callback after ${tapMissingTimeout.inMilliseconds}ms after pressing'
        '(slot=${tap.slot}, press ${(pressUs / 1000).round()}ms, displacement ${moved.toStringAsFixed(1)}px)'
        '${rec.hitTest}',
      );
    });
  }

  /// The global sequence number of the universal click (the number of times the "like click" was
  /// lifted).
  static int _globalTapSeq = 0;

  /// The last "like click" lift time (microseconds) is used to calculate the user's click rhythm.
  static int _lastGlobalTapUpUs = -1;

  /// Record a general click and review "whether there is a business response" after 400ms.
  ///
  /// ## How to select the counting window (corrected on 2026-11-28, key)
  ///
  /// Previously, only one count snapshot was taken at the moment of "lifting" ⇒
  /// **Rebuilds/notifications** that occurred within the **press window (press → lift) were all
  /// missed**. And "rebuild to replace the controls → the gesture was cancelled" is exactly what
  /// needs to be checked - missing it is equivalent to throwing away the most critical evidence.
  ///
  /// Now take **twice**:
  /// * `Press` Take a photo at any time ⇒ The increment of "press within the window";
  /// * `lift` Takes a photo every time ⇒ "within 400ms after lifting" increment.
  ///
  /// ⇒ The two sets of numbers `within press` and `within 400ms` in the log can directly answer: "Has the control
  /// been rebuilt before lifting?"
  static void _reportGlobalTap(
    PointerEvent upEvent,
    _PointerRecord rec,
    int pressUs,
    double moved,
  ) {
    final nowUs = _clock.elapsedMicroseconds;
    _globalTapSeq++;
    final seq = _globalTapSeq;
    final sinceLastUs = _lastGlobalTapUpUs < 0
        ? -1
        : nowUs - _lastGlobalTapUpUs;
    _lastGlobalTapUpUs = nowUs;

    // Press increments within the window (press → lift).
    final atUp = BuildTriggerCounter.snapshot();
    final atDown = rec.countersAtDown;
    final pFm = atUp[0] - atDown[0];
    final pMedia = atUp[1] - atDown[1];
    final pBrowse = atUp[2] - atDown[2];
    final pHome = atUp[3] - atDown[3];
    final pGrid = atUp[4] - atDown[4];
    final pNav = atUp[5] - atDown[5];

    Timer(const Duration(milliseconds: 400), () {
      final after = BuildTriggerCounter.snapshot();
      final dFm = after[0] - atUp[0];
      final dMedia = after[1] - atUp[1];
      final dBrowse = after[2] - atUp[2];
      final dHome = after[3] - atUp[3];
      final dGrid = after[4] - atUp[4];
      final dNav = after[5] - atUp[5];
      // ⚠️ Navigation events must be counted as "responsive" (eleventh round of revisions on 2026-11-28).
      //
      // Before, I only looked at "Browse/Homepage/Grid. Has it been rebuilt?" ⇒ **Open a new page** and it will not be rebuilt.
      // In these three places, the provider will not be notified. ⇒ A click that "successfully opened the video page" will be judged as
      // "No response within 400ms". The 6 clicks on category cards in the real machine log are all misjudgments like this.
      // The direction of the investigation was deflected for a whole round (I thought it was "the click was swallowed", but it was actually "the page was not opened").
      final afterReacted = (dFm + dMedia + dBrowse + dHome + dGrid + dNav) > 0;
      final pressReacted = (pFm + pMedia + pBrowse + pHome + pGrid + pNav) > 0;
      WebdavDebugLog.logAlways(
        '[tap] Click #$seq Lift ${sinceLastUs < 0 ? '-' : (sinceLastUs / 1000).round()}ms since last time'
        'Press ${(pressUs / 1000).round()}ms Displacement ${moved.toStringAsFixed(1)}px'
        'Press within ${pressReacted ? 'responsive' : 'no response'}'
        'notification fm=$pFm media=$pMedia rebuild browse=$pBrowse homepage=$pHome grid=$pGrid navigation=$pNav |'
        'Within 400ms${afterReacted ? 'responsive' : 'no response'}'
        'notification fm=$dFm media=$dMedia rebuild browse=$dBrowse homepage=$dHome grid=$dGrid navigation=$dNav'
        '${rec.hitTest}',
      );
    });
  }

  // ── Frame time ──────────────────────────────────────────────────────

  /// A snapshot of each counter (used to calculate increments) from the last print.
  static List<int>? _lastCounterSnapshot;

  static void _handleFrameTimings(List<FrameTiming> timings) {
    for (final t in timings) {
      final localNowUs = _clock.elapsedMicroseconds;

      final total = t.totalSpan;
      if (total < frameThreshold) continue;
      if (localNowUs - _lastFrameReportUs < reportInterval.inMicroseconds)
        break;
      _lastFrameReportUs = localNowUs;

      // ── vsyncOverhead: How long has the main thread been blocked ───────────────────────
      //
      // `vsyncOverhead` = buildStart − vsyncStart, that is, "after the vsync signal comes,
      // How long did it take for the UI thread to start building this frame?"
      //
      // **This is the most direct quantitative indicator of "key points twice"**: During this period, the Android main thread
      // MotionEvent is not processed, IME keys are not processed, and every touch of the user is queued.
      //
      // I couldn't see it by just looking at `build` / `raster` before: it appeared in the real machine log.
      // `Frame drop 1812ms (build 0ms, raster 19ms)` - build and raster are both 0,
      // It means that these 1812ms are not in Flutter's build/raster at all, but
      // "The main thread was occupied by something else for a full 1.8 seconds."
      final vsyncWaitMs = t.vsyncOverhead.inMilliseconds;

      // ── UI → Raster handover delay ───────────────────────────────────────
      //
      // rasterStart − buildFinish: After the UI thread hands the frame to the raster thread,
      // How long does the raster thread wait before starting its work? When the raster thread cannot be queued (for example, GPU is busy,
      // or the previous frame has not been finished), it will be significantly greater than 0.
      final buildFinishUs = t.timestampInMicroseconds(
        ui.FramePhase.buildFinish,
      );
      final rasterStartUs = t.timestampInMicroseconds(
        ui.FramePhase.rasterStart,
      );
      final handoffMs = (buildFinishUs > 0 && rasterStartUs > 0)
          ? ((rasterStartUs - buildFinishUs) / 1000).round()
          : -1;

      // ── Reconstructed source ──────────────────────────────────────────────
      //
      // Just looking at "Build in 50ms", I can't tell who triggered this rebuild.
      // With the **increment** count of each trigger point here, the next log can be directly distinguished:
      // · The count is increasing ⇒ The provider notification reruns the entire page (to narrow the subscription range);
      // · The count does not move ⇒ Build+layout+paint caused by scrolling/animation (to reduce drawing costs).
      // The two causes of cultivation are completely opposite and must be distinguished first.
      final now = BuildTriggerCounter.snapshot();
      final prev = _lastCounterSnapshot;
      _lastCounterSnapshot = now;
      final dFm = prev == null ? now[0] : now[0] - prev[0];
      final dMedia = prev == null ? now[1] : now[1] - prev[1];
      final dBrowse = prev == null ? now[2] : now[2] - prev[2];
      final dHome = prev == null ? now[3] : now[3] - prev[3];
      final dGrid = prev == null ? now[4] : now[4] - prev[4];

      // layerCache / pictureCache is the resource cache occupation of **GPU side** (Skia's
      // resource cache / display list cache), unit MB. They are not Dart heaps,
      // But **will be included in the process's RSS** ⇒ Android's onTrimMemory sees them.
      //
      // This item is the key evidence that connects "frame drops" and "the system continues to report low memory":
      // If the layerCache resides in a few hundred MB, that would also explain
      // ① raster is slow (textures are uploaded/recycled in large batches every frame);
      // ② The system repeatedly calls back didHaveMemoryPressure (and the three caches on the Dart side are empty).
      WebdavDebugLog.logAlways(
        '[tap] dropped frame ${total.inMilliseconds}ms'
        '(build ${t.buildDuration.inMilliseconds}ms, '
        'raster ${t.rasterDuration.inMilliseconds}ms, '
        'vsync waits for ${vsyncWaitMs}ms,'
        'UI→Raster ${handoffMs}ms,'
        'layerCache ${t.layerCacheMegabytes.toStringAsFixed(1)}MB, '
        'pictureCache ${t.pictureCacheMegabytes.toStringAsFixed(1)}MB, '
        'ΔNotification fm=$dFm media=$dMedia,'
        'ΔReconstruction Browse=$dBrowse Home=$dHome Grid=$dGrid)',
      );
    }
  }
}

/// A record of the pointer being pressed.
class _PointerRecord {
  _PointerRecord({
    required this.osTime,
    required this.fwAtUs,
    required this.position,
    required this.countersAtDown,
    required this.gestureSeq,
    required this.hitTest,
  });

  /// The sequence number of this gesture (how many times it was pressed) is used to align the three
  /// types of logs of "press", "lift" and "long press conditions" to the same gesture.
  final int gestureSeq;

  /// **Summary of the hit test chain at the moment of pressing (see [_describeHitTest]).
  ///
  /// Purpose: Determine "whether the finger falls on a control with a long press recognizer." The
  /// control type cannot be obtained in the official package (`debugCreator` is only assigned in
  /// the debug build), and can only be identified by the number of
  /// `RenderPointerListener`/`RenderSemanticsGestureHandler` in the path (category card=3/browse
  /// item=2/bottom column item=2).
  final String hitTest;

  /// The event time recorded by the system (down moment).
  final Duration osTime;

  /// The monotonic time in microseconds when the framework processes down.
  final int fwAtUs;

  /// The pressed position is used to calculate the maximum displacement.
  final Offset position;

  /// A snapshot of the reconstruction/notification count at the moment of pressing.
  ///
  /// Used to answer "Have the controls been rebuilt during the window pressing → lifting" - this is
  /// the most common cause of "click swallowed" (Element is replaced ⇒ flying gesture is disposed).
  final List<int> countersAtDown;

  double _maxMove = 0;

  /// Maximum displacement relative to the pressed point.
  double get maxMoveFromStart => _maxMove;

  /// Number of MOVE events received during this period.
  int moveCount = 0;

  void move(Offset p) {
    moveCount++;
    final d = (p - position).distance;
    if (d > _maxMove) _maxMove = d;
  }
}

/// A control-level "press → callback" pairing record.
class _ControlTap {
  _ControlTap({
    required this.pointer,
    required this.slot,
    required this.atUs,
    required this.fired,
  });

  /// The corresponding pointer id (aligned with the global pointer record).
  final int pointer;

  /// The slot index reported by the control (only used for log positioning, does not contain
  /// sensitive information).
  final int slot;

  /// The monotonic moment in microseconds when a press was received.
  final int atUs;

  /// Whether the onTap callback has arrived.
  bool fired;
}

/// Foreground and background state observers: feed life cycle changes to probes.
///
/// The only purpose of existence: **Remove the "duration of the application to the background" from
/// the "main thread blocking"**. During the background period, the Dart timer is suspended, and the
/// heartbeat is bound to be a lot late when returning to the foreground - that amount is caused by
/// the user switching the application to the background and then switching it back, not the
/// application being stuck. Without this observer, false positives like `main thread blocked 13660ms` will appear
/// in the log.
class _ProbeLifecycleObserver extends WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    TapLatencyProbe.onLifecycle(state);
  }
}
