import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import 'desktop_lyric_service.dart';
import 'lyric_parser.dart';

/// Desktop lyrics controller (single case)
///
/// Manage the location monitoring and updating of desktop lyrics independently from the widget life
/// cycle.
///
/// **Resolved problem**: When the user returns from the audio player page (non-background mode
/// dispose, or the background mode widget is destroyed but the player is still running), the
/// `player.stream.position` listener originally mounted on the widget fails due to the `!mounted`
/// check, causing the desktop lyrics floating window to be displayed but the text is stuck and not
/// updated.
///
/// This controller holds `StreamSubscription` by itself and continues to monitor the playback
/// position after [start]. Even if the widget is destroyed, the lyrics of the floating window can
/// be updated normally.
class DesktopLyricController {
  DesktopLyricController._();
  static final DesktopLyricController instance = DesktopLyricController._();

  Player? _player;
  StreamSubscription<Duration>? _positionSub;

  /// Current lyrics data
  List<LyricLine>? _lyrics;

  /// Color configuration (ARGB int)
  int? _highlightColor;
  int? _normalColor;

  /// The last pushed text and highlighted position, used for throttling
  String? _lastText;
  int _lastHighlightLen = -1;

  /// Overall lyrics offset (milliseconds): Positive value = lyric is delayed, negative value =
  /// lyric is advanced. 0 = No offset.
  int _offsetMs = 0;

  /// heartbeat counter
  int _heartbeatCounter = 0;
  static const int _heartbeatInterval = 20;
  bool _recovering = false;

  /// Whether it is running (started and not stopped)
  bool get isRunning => _positionSub != null;

  /// Update lyrics data (called when lyrics are loaded or songs are switched)
  void setLyrics(List<LyricLine>? lyrics) {
    _lyrics = lyrics;
    // Reset throttling cache after lyrics change to ensure next push
    _lastText = null;
    _lastHighlightLen = -1;
  }

  /// Set color
  void setColors({int? highlightColor, int? normalColor}) {
    _highlightColor = highlightColor;
    _normalColor = normalColor;
  }

  /// Set the overall offset of lyrics (in milliseconds); reset the throttling cache after changes
  /// to ensure that the new offset is pushed immediately.
  void setOffsetMs(int ms) {
    if (_offsetMs == ms) return;
    _offsetMs = ms;
    _lastText = null;
    _lastHighlightLen = -1;
  }

  /// Apply lyrics offset: Shift the playback position to the lyrics timeline.
  Duration _applyOffset(Duration position) =>
      Duration(milliseconds: position.inMilliseconds - _offsetMs);

  /// Start location monitoring
  ///
  /// Called when the widget enables desktop lyrics or restores desktop lyrics. If it is already
  /// running, the old listener will be canceled first and then a new one will be created.
  void start(Player player) {
    if (_player == player && _positionSub != null) return;
    stop();
    _player = player;
    _positionSub = player.stream.position.listen(_onPositionChanged);
  }

  /// Stop position monitoring (do not hide the floating window)
  void stop() {
    _positionSub?.cancel();
    _positionSub = null;
    _player = null;
  }

  /// If what is being tracked is [player], stop tracking (**Do not move the floating window
  /// display**).
  ///
  /// Called by `Z3nF113AudioHandler._retirePlayer` when retiring (destroying) a player: After the
  /// audio background playback is taken over by the video session, this controller may still hold
  /// the destroyed player. The identity judgment is used to avoid accidentally stopping the
  /// tracking of the **new** player (for example, the page has switched to a new track).
  void stopIfPlayer(Player player) {
    if (identical(_player, player)) stop();
  }

  /// Completely stop and reset all state
  void reset() {
    stop();
    _lyrics = null;
    _highlightColor = null;
    _normalColor = null;
    _lastText = null;
    _lastHighlightLen = -1;
    _offsetMs = 0;
    _heartbeatCounter = 0;
    _recovering = false;
  }

  void _onPositionChanged(Duration position) {
    _update(position);
  }

  /// Update desktop lyrics based on current location
  void _update(Duration position) {
    final pos = _applyOffset(position);
    final line = _getCurrentLyricLine(pos);
    final text = line?.text ?? '';
    final highlightLen = _calcHighlightLen(line, pos);

    if (text != _lastText || highlightLen != _lastHighlightLen) {
      _lastText = text;
      _lastHighlightLen = highlightLen;
      DesktopLyricService.instance.updateLyric(
        text,
        highlightLen: highlightLen,
        highlightColor: _highlightColor,
        normalColor: _normalColor,
      );
    }

    // heartbeat check
    _heartbeatCounter++;
    if (_heartbeatCounter >= _heartbeatInterval && !_recovering) {
      _heartbeatCounter = 0;
      _checkAndRecover();
    }
  }

  /// Check whether the floating window is still displayed. If it disappears, it will be restored
  /// automatically.
  Future<void> _checkAndRecover() async {
    if (_recovering) return;
    final stillShowing = await DesktopLyricService.instance.isShowing();
    if (!stillShowing && _player != null) {
      _recovering = true;
      try {
        final pos = _applyOffset(_player!.state.position);
        final line = _getCurrentLyricLine(pos);
        final text = line?.text ?? '';
        final highlightLen = _calcHighlightLen(line, pos);
        await DesktopLyricService.instance.show(
          text,
          highlightColor: _highlightColor,
          normalColor: _normalColor,
        );
        DesktopLyricService.instance.updateLyric(
          text,
          highlightLen: highlightLen,
          highlightColor: _highlightColor,
          normalColor: _normalColor,
        );
        _lastText = text;
        _lastHighlightLen = highlightLen;
      } catch (e) {
        debugPrint('[DesktopLyricController] recover failed: $e');
      } finally {
        _recovering = false;
      }
    }
  }

  /// Find the current lyric line that should be displayed
  LyricLine? _getCurrentLyricLine(Duration position) {
    if (_lyrics == null || _lyrics!.isEmpty) return null;
    final index = LyricParser.findCurrentLineIndex(_lyrics!, position);
    if (index < 0 || index >= _lyrics!.length) return null;
    return _lyrics![index];
  }

  /// Count the number of highlighted characters verbatim
  int _calcHighlightLen(LyricLine? line, Duration position) {
    if (line == null || !line.hasWordTimestamps || line.words == null) {
      return line != null ? line.text.length : 0;
    }

    final words = line.words!;
    final posMs = position.inMilliseconds;
    int charCount = 0;

    for (int i = 0; i < words.length; i++) {
      final word = words[i];
      final wordTs = word.timestamp.inMilliseconds;

      if (posMs < wordTs) break;

      int wordDuration = 300;
      if (i + 1 < words.length) {
        final nextTs = words[i + 1].timestamp.inMilliseconds;
        final gap = nextTs - wordTs;
        if (gap > 0 && gap < 5000) {
          wordDuration = gap;
        }
      }

      final elapsed = posMs - wordTs;
      final progress = (elapsed / wordDuration).clamp(0.0, 1.0);

      if (progress >= 1.0) {
        charCount += word.text.length;
      } else {
        charCount += (word.text.length * progress).round();
        break;
      }
    }

    return charCount.clamp(0, line.text.length);
  }
}
