import 'package:flutter/material.dart';

/// Play page progress component: detailed progress bar + current progress/total duration
/// annotation.
///
/// The progress bar is the only control that carries seek gestures (click/drag). Press
/// quickly/slowly/long press/drag to follow the same Listener path (see [_seekPointerId]
/// annotation); the lower two sides display the current progress and total duration respectively.
class AudioWaveformWidget extends StatefulWidget {
  final Duration position;
  final Duration duration;
  final Color accentColor;
  final ValueChanged<Duration> onSeek;
  final VoidCallback? onSeekStart;

  /// Called when the drag/click is canceled (neither tap nor pan completed).
  ///
  /// Must be provided: The caller uses [onSeekStart] to set the "Draging" flag to true and reset it
  /// in onSeek; once the gesture is canceled, onSeek will never be triggered, the flag will be
  /// permanently stuck in true, and the progress stream will be completely discarded ⇒ The
  /// lyrics/progress bar will no longer be updated. Previously, only tap cancellation was handled,
  /// and pan cancellation (the finger slides out of the control and is taken over by the parent)
  /// has no exit.
  final VoidCallback? onSeekCancel;

  /// Compact mode (horizontal and other short viewports): The progress bar shrinks as a whole.
  final bool compact;

  const AudioWaveformWidget({
    super.key,
    required this.position,
    required this.duration,
    required this.accentColor,
    required this.onSeek,
    this.onSeekStart,
    this.onSeekCancel,
    this.compact = false,
  });

  @override
  State<AudioWaveformWidget> createState() => _AudioWaveformWidgetState();
}

class _AudioWaveformWidgetState extends State<AudioWaveformWidget> {
  double? _dragPercentage;
  double? _pendingPositionPercentage;
  DateTime? _pendingSetTime;

  double get _trackHeight => widget.compact ? 12 : 16;

  /// The pointer id of the progress bar being pressed/draged (only the first pressed pointer is
  /// tracked to avoid multiple fingers interrupting each other).
  ///
  /// Listener is used here instead of GestureDetector: if the latter has both tap and pan, the two
  /// will compete with each other in the gesture arena - when slow/long pressing, the finger moves
  /// slightly beyond the touch slop, pan preemption causes the tap to be canceled, and the cancel
  /// callback will clear the shared drag value, and there is no value to submit when lifting ⇒ The
  /// performance is "must press quickly, slow press or long press the progress bar will bounce back
  /// to the original point". Listener does not participate in the arena, fast press / slow press /
  /// long press / drag to take the same path, the behavior is consistent.
  int? _seekPointerId;

  void _updateDragPercentage(Offset localPosition, double width) {
    if (width <= 0) return;
    setState(() {
      _dragPercentage = (localPosition.dx / width).clamp(0.0, 1.0);
      _pendingPositionPercentage = null;
    });
  }

  void _finalizeSeek(double safeDur) {
    if (_dragPercentage != null) {
      final targetMs = safeDur * _dragPercentage!;
      widget.onSeek(Duration(milliseconds: targetMs.toInt()));
      setState(() {
        _pendingPositionPercentage = _dragPercentage;
        _pendingSetTime = DateTime.now();
        _dragPercentage = null;
      });
    } else {
      // When it does not fall into a valid drag value, the caller must also be given an exit, otherwise it will be set to true.
      // The "dragging" sign is permanently stuck, and the progress flow is completely discarded (see the old pitfall in the comments below).
      widget.onSeekCancel?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final safeDur = widget.duration.inMilliseconds > 0
        ? widget.duration.inMilliseconds.toDouble()
        : 1.0;

    if (_pendingPositionPercentage != null) {
      final targetMs = safeDur * _pendingPositionPercentage!;
      final diff = (widget.position.inMilliseconds - targetMs).abs();
      final elapsed = _pendingSetTime != null
          ? DateTime.now().difference(_pendingSetTime!).inMilliseconds
          : 1000;

      if (diff < 1200 || elapsed > 800) {
        _pendingPositionPercentage = null;
        _pendingSetTime = null;
      }
    }

    final percentage = _dragPercentage ??
        _pendingPositionPercentage ??
        (widget.position.inMilliseconds / safeDur).clamp(0.0, 1.0);

    final accent = widget.accentColor;

    // Progress bar fill: horizontal accent color gradient.
    final trackFill = LinearGradient(
      colors: [accent, Color.lerp(accent, Colors.white, 0.35)!],
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final track = MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (e) {
              if (_seekPointerId != null) return;
              _seekPointerId = e.pointer;
              widget.onSeekStart?.call();
              _updateDragPercentage(e.localPosition, constraints.maxWidth);
            },
            onPointerMove: (e) {
              if (_seekPointerId != e.pointer) return;
              _updateDragPercentage(e.localPosition, constraints.maxWidth);
            },
            onPointerUp: (e) {
              if (_seekPointerId != e.pointer) return;
              _seekPointerId = null;
              _finalizeSeek(safeDur);
            },
            onPointerCancel: (e) {
              if (_seekPointerId != e.pointer) return;
              _seekPointerId = null;
              setState(() {
                _dragPercentage = null;
              });
              widget.onSeekCancel?.call();
            },
            child: SizedBox(
              height: _trackHeight,
              child: Center(
                child: SizedBox(
                  height: 5,
                  width: constraints.maxWidth,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      // track bottom
                      Positioned.fill(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: theme.colorScheme.onSurface
                                .withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                      ),
                      // Played fill
                      Positioned.fill(
                        child: FractionallySizedBox(
                          widthFactor: percentage,
                          alignment: Alignment.centerLeft,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: trackFill,
                              borderRadius: BorderRadius.circular(3),
                            ),
                          ),
                        ),
                      ),
                      // drag handle
                      Align(
                        alignment: Alignment(percentage * 2 - 1, 0),
                        child: Container(
                          width: widget.compact ? 9 : 11,
                          height: widget.compact ? 9 : 11,
                          decoration: BoxDecoration(
                            color: Colors.white,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: accent,
                              width: 2,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.25),
                                blurRadius: 4,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

        // ── Time mark: current progress is on the left, total duration is on the right ────────────────
        // The drag target time is displayed immediately during dragging (the position stream takes over after you let go).
        String fmt(double ms) {
          final d = Duration(milliseconds: ms.round());
          final h = d.inHours;
          final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
          final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
          return h > 0 ? '$h:$m:$s' : '$m:$s';
        }

        final shownMs = _dragPercentage != null
            ? safeDur * _dragPercentage!
            : widget.position.inMilliseconds.toDouble();
        final timeStyle = theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
          fontFeatures: const [FontFeature.tabularFigures()],
        );
        final timeRow = Padding(
          padding: const EdgeInsets.only(top: 0),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(fmt(shownMs), style: timeStyle),
              Text(fmt(safeDur), style: timeStyle),
            ],
          ),
        );

        return Column(
          children: [
            track,
            timeRow,
          ],
        );
      },
    );
  }
}
