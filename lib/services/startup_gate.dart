import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import 'webdav_debug_log.dart';

/// Cold start "quiet period" gate.
///
/// Scenario: After turning on "Start Application Protection", the moment the user finishes typing
/// PIN and clicks to unlock, the input method begins to collapse (animation on the system side is
/// 250~400ms, slower on MIUI/HyperOS). If you start a full media scan (MediaStore pull + disk cache
/// deserialization + sorting, large storage of tens of thousands of items) or an exhaustive catalog
/// at the same time, the main isolate will be filled up - every frame of the collapse animation is
/// waiting for the next frame. The performance is "after entering the password, enter the category
/// page, and the keyboard slowly retracts".
///
/// Actual measurement comparison: The keyboard pops up without any lag (it was still stuck on the
/// gate page at that time, with only a small input box), and it only lags when it is retracted. The
/// three things of "first frame of home page + media scanning + directory exhaustion" are all
/// squeezed in after the unlocked frame.
///
/// usage:
/// 1. Call [armAfterUnlock] when the unlock gate passes;
/// 2. Heavy work (media scan/directory exhaustion) on any master isolate starts with `await waitIfSettling()`.
///
/// The criterion is to read the **real** `viewInsets.bottom` first (no guessing the fixed duration,
/// each ROM animation has different lengths), and at the same time retain a minimum wait: some ROM
/// sets the insets to 0 when the animation **starts**, and only looking at the insets will make the
/// gate useless.
class StartupGate {
  StartupGate._();

  static final StartupGate instance = StartupGate._();

  /// Quiet period expiration time; null means it is not currently in the silent period.
  DateTime? _until;

  /// Shared waiting: When multiple heavy jobs come in at the same time, only one poll is run and
  /// they are released together.
  Future<void>? _pending;

  /// The upper limit of the silent period (the bottom limit): In case the insets are never
  /// available or the keyboard is abnormal, you cannot wait indefinitely.
  static const Duration _window = Duration(milliseconds: 2000);

  /// Minimum wait: overrides the lower limit of IME folding animation (does not depend on whether
  /// insets is reset to zero in advance).
  static const Duration _minWait = Duration(milliseconds: 420);

  /// Buffering after the keyboard is retracted: Leave a few frames for decoding the first screen
  /// image and ending the page transition.
  static const Duration _tail = Duration(milliseconds: 160);

  /// Polling interval: read-only metrics, no rebuilding, no build.
  static const Duration _poll = Duration(milliseconds: 32);

  static const Duration _coldStartMinWait = Duration(seconds: 1);
  static const Duration _coldStartQuiet = Duration(milliseconds: 800);
  static const Duration _coldStartMaxWait = Duration(seconds: 6);

  DateTime? _coldStartAt;
  DateTime? _lastInputAt;
  bool _inputObserverAttached = false;

  void armColdStart() {
    final now = DateTime.now();
    _coldStartAt = now;
    _lastInputAt = now;
    if (_inputObserverAttached) return;
    _inputObserverAttached = true;
    GestureBinding.instance.pointerRouter.addGlobalRoute(
      _handlePointerActivity,
    );
  }

  void noteInput() {
    if (_coldStartAt == null) return;
    _lastInputAt = DateTime.now();
  }

  void _handlePointerActivity(PointerEvent event) {
    noteInput();
  }

  Future<void> waitForColdStartIdle() async {
    final startedAt = _coldStartAt;
    if (startedAt == null) return;
    final deadline = startedAt.add(_coldStartMaxWait);
    final notBefore = startedAt.add(_coldStartMinWait);

    while (true) {
      final now = DateTime.now();
      final quietAfter = (_lastInputAt ?? startedAt).add(_coldStartQuiet);
      if ((!now.isBefore(notBefore) && !now.isBefore(quietAfter)) ||
          !now.isBefore(deadline)) {
        break;
      }
      await Future<void>.delayed(_poll);
    }

    _coldStartAt = null;
    _lastInputAt = null;
    WebdavDebugLog.logAlways(
      '[startup] Background initialization awaiting input quiet'
      '${DateTime.now().difference(startedAt).inMilliseconds}ms',
    );
  }

  /// Whether it is currently in a silent period.
  bool get isSettling {
    final until = _until;
    return until != null && DateTime.now().isBefore(until);
  }

  /// Called when the unlock gate passes: mark the following period as the main isolate silent
  /// period.
  void armAfterUnlock() {
    _until = DateTime.now().add(_window);
    _pending = null;
  }

  /// During the silent period, wait until "keyboard is closed + buffering"; during the non-quiet
  /// period, return immediately.
  ///
  /// Multiple concurrent calls share the same Future and will not poll each one.
  Future<void> waitIfSettling() {
    if (!isSettling) return Future<void>.value();
    return _pending ??= _settle().whenComplete(() => _pending = null);
  }

  Future<void> _settle() async {
    final startedAt = DateTime.now();
    final deadline = startedAt.add(_window);
    final minUntil = startedAt.add(_minWait);

    while (DateTime.now().isBefore(deadline)) {
      final inset =
          WidgetsBinding
              .instance
              .platformDispatcher
              .implicitView
              ?.viewInsets
              .bottom ??
          0;
      final now = DateTime.now();
      // It is released only if both conditions are met: the keyboard is indeed put away and the minimum wait has passed.
      if (inset <= 0 && !now.isBefore(minUntil)) break;
      await Future<void>.delayed(_poll);
    }

    await Future<void>.delayed(_tail);
  }
}
