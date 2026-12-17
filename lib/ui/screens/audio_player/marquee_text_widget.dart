import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

/// Marquee component that scrolls a too-long single line of text leftward in a loop.
/// - When the text width does not exceed the available width, display it statically in the original style (no scrolling).
/// - When the text is too wide, scroll left seamlessly as "text + gap + text" in a loop.
/// - Speed is controlled precisely by [speed] (logical pixels/second); a Ticker computes displacement from accumulated time
///   to avoid abnormal speed caused by repeatedly assigning AnimationController.duration.
class MarqueeText extends StatefulWidget {
  final String text;
  final TextStyle? style;
  final TextAlign textAlign;

  /// Gap between two text copies (logical pixels), also the interval of the scroll loop.
  final double gap;

  /// Scroll speed (logical pixels/second); larger is faster.
  final double speed;

  /// Whether active (e.g., currently playing). When false, scrolling stops together with [scrollWhenPaused].
  final bool active;

  /// Whether to keep scrolling while inactive (paused).
  final bool scrollWhenPaused;

  const MarqueeText({
    super.key,
    required this.text,
    this.style,
    this.textAlign = TextAlign.center,
    this.gap = 60,
    this.speed = 5,
    this.active = true,
    this.scrollWhenPaused = true,
  });

  @override
  State<MarqueeText> createState() => _MarqueeTextState();
}

class _MarqueeTextState extends State<MarqueeText>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _elapsed = Duration.zero;
  bool _overflow = false;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick)..start();
  }

  void _onTick(Duration elapsed) {
    if (!_overflow) return;
    _elapsed = elapsed;
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        final tp = TextPainter(
          text: TextSpan(text: widget.text, style: widget.style),
          maxLines: 1,
          textDirection: Directionality.of(context),
        )..layout();
        final textWidth = tp.width;
        final textHeight = tp.height;
        _overflow = textWidth > maxWidth;

        // Not too wide: display statically, same as a normal Text
        if (!_overflow) {
          return Text(
            widget.text,
            style: widget.style,
            textAlign: widget.textAlign,
            maxLines: 1,
            overflow: TextOverflow.visible,
          );
        }

        // Too wide but not scrolling: park at the start (left-aligned and clipped)
        final shouldScroll = widget.scrollWhenPaused || widget.active;
        if (!shouldScroll) {
          return SizedBox(
            height: textHeight,
            child: ClipRect(
              child: Align(
                alignment: Alignment.center,
                child: Text(
                  widget.text,
                  style: widget.style,
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                ),
              ),
            ),
          );
        }

        // Scroll left in a loop: compute the current displacement at constant speed (px/s)
        final total = textWidth + widget.gap;
        final cycleSec = total / widget.speed;
        final phase = (_elapsed.inMicroseconds / 1000000) % cycleSec;
        final offset = -phase * widget.speed;

        return SizedBox(
          height: textHeight,
          child: ClipRect(
            child: Align(
              alignment: Alignment.centerLeft,
              child: Transform.translate(
                offset: Offset(offset, 0),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.text,
                      style: widget.style,
                      maxLines: 1,
                      overflow: TextOverflow.visible,
                    ),
                    SizedBox(width: widget.gap),
                    Text(
                      widget.text,
                      style: widget.style,
                      maxLines: 1,
                      overflow: TextOverflow.visible,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
