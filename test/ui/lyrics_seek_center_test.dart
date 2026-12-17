import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/lyric_animation_style.dart';
import 'package:z3nf113/services/lyric_parser.dart';
import 'package:z3nf113/ui/screens/audio_player/lyrics_view_widget.dart';

/// After fast forwarding/rewinding, the current playing line must return to the center of the
/// viewport.
///
/// What returns is the old implementation of "estimating the offset at a fixed 56dp/row when the
/// target row has not been constructed by the ListView": the real row height of large font style
/// (meteor / drop / cube / wave...) is 65~100dp, and it is estimated to be offset by several
/// hundred dp. If the RenderBox cannot be obtained after retrying, the current row is not in the
/// center of the screen, or even completely invisible.
void main() {
  // 60 lines, 4 seconds per line. The fast-forward target line (50) and the fast-rewind target line (4) are deliberately written as very long sentences——
  // It will be folded into multiple visual lines, obviously higher than the ordinary lines, so that in the test, the list items that have been constructed can be
  // Recognize it as an absolute check of "whether it is centered" (the target row of another jump is not in the construction scope at this time).
  final buffer = StringBuffer();
  for (var i = 0; i < 60; i++) {
    final total = i * 4;
    final m = (total ~/ 60).toString().padLeft(2, '0');
    final s = (total % 60).toString().padLeft(2, '0');
    final text = (i == 4 || i == 50)
        ? '\u7b2c $i \u884c\u662f\u4e00\u53e5\u7279\u522b\u7279\u522b\u957f\u7684\u6b4c\u8bcd\u5185\u5bb9\u7528\u6765\u5236\u9020\u4e00\u4e2a\u660e\u663e\u66f4\u9ad8\u7684\u5217\u8868\u9879'
              '\u4fbf\u4e8e\u5728\u6d4b\u8bd5\u91cc\u8ba4\u51fa\u5b83\u5e76\u6821\u9a8c\u5b83\u662f\u5426\u505c\u5728\u5c4f\u5e55\u6b63\u4e2d\u95f4\u7684\u4f4d\u7f6e\u4e0a'
        : '\u7b2c $i \u884c';
    buffer.writeln('[$m:$s.00]$text');
  }
  final lyrics = LyricParser.parse(buffer.toString());

  Widget app(Duration pos, LyricAnimationStyle style, double height) {
    return MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 380,
          height: height,
          child: LyricsViewWidget(
            lyrics: lyrics,
            position: pos,
            accentColor: const Color(0xFFCDDC39),
            style: style,
            isPlaying: true,
          ),
        ),
      ),
    );
  }

  /// The distance (dp) between the center of the highest item in the built list and the center of
  /// the viewport.
  double tallestItemOffsetFromCenter(WidgetTester tester) {
    final viewport = tester.getRect(find.byType(ListView));
    final items = find.descendant(
      of: find.byType(ListView),
      matching: find.byType(GestureDetector),
    );
    Rect? tallest;
    for (final element in items.evaluate()) {
      final box = element.renderObject as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      if (tallest == null || rect.height > tallest.height) tallest = rect;
    }
    expect(tallest, isNotNull, reason: 'No rows were constructed in the list');
    return (tallest!.center.dy - viewport.center.dy).abs();
  }

  double scrollOffset(WidgetTester tester) => tester
      .state<ScrollableState>(find.byType(Scrollable).first)
      .position
      .pixels;

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
  }

  for (final height in [260.0, 700.0]) {
    for (final style in [
      LyricAnimationStyle.meteor,
      LyricAnimationStyle.drop,
      LyricAnimationStyle.cube,
      LyricAnimationStyle.wave,
      LyricAnimationStyle.classic,
      LyricAnimationStyle.echo,
    ]) {
      testWidgets('Center the current line after fast forward ${style.name} h=$height', (tester) async {
        await tester.pumpWidget(app(Duration.zero, style, height));
        await settle(tester);
        // 0s -> 200s: Spanning 50 rows, the target row must not have been built yet.
        await tester.pumpWidget(
          app(const Duration(seconds: 200), style, height),
        );
        await settle(tester);
        expect(
          tallestItemOffsetFromCenter(tester),
          lessThan(4.0),
          reason: 'The current line does not return to the center of the viewport after fast forwarding',
        );
      });

      testWidgets('Center the current line after rewinding ${style.name} h=$height', (tester) async {
        await tester.pumpWidget(
          app(const Duration(seconds: 200), style, height),
        );
        await settle(tester);
        // 200s -> 16s: Across 46 rows, the target row has also not been built yet.
        await tester.pumpWidget(
          app(const Duration(seconds: 16), style, height),
        );
        await settle(tester);
        expect(
          tallestItemOffsetFromCenter(tester),
          lessThan(4.0),
          reason: 'The current line does not return to the center of the viewport after rewinding',
        );
      });

      testWidgets('Fast forward immediately after manual swiping and still be centered ${style.name} h=$height', (tester) async {
        await tester.pumpWidget(app(Duration.zero, style, height));
        await settle(tester);
        // The user first manually scrolls through the lyrics (_isUserScrolling will be set, and automatic scrolling will be suppressed by default within 4 seconds).
        await tester.drag(find.byType(ListView), const Offset(0, -160));
        await tester.pump();
        expect(scrollOffset(tester), greaterThan(0), reason: 'Precondition: Manual sliding does not take effect');
        // Then click the waveform to fast forward: Fast forward must ignore the manual scrolling just now and re-center.
        await tester.pumpWidget(
          app(const Duration(seconds: 200), style, height),
        );
        await settle(tester);
        expect(
          tallestItemOffsetFromCenter(tester),
          lessThan(4.0),
          reason: 'Fast forward after manual sliding, the current line does not return to the center of the viewport',
        );
        // Manual scrolling will hang a 4s "suppress automatic scrolling" timer, and no pending timer will be left after running it.
        await tester.pump(const Duration(seconds: 5));
      });
    }
  }
}
