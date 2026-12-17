import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/lyric_animation_style.dart';
import 'package:z3nf113/services/lyric_parser.dart';
import 'package:z3nf113/services/lyric_timeline.dart';
import 'package:z3nf113/ui/screens/audio_player/lyrics_view_widget.dart';

/// "Word-by-word redraw" style smoke testing.
///
/// These styles (meteor/drop/burst/cube/punch/wave) are drawn word by word by `_MotionLinePainter`,
/// and the drawing path is completely different from "whole line TextPainter + cropping". It is
/// most likely to step on boundary situations such as word boundary crossing/fill.index falling at
/// the end of a line/before the beginning of a sentence. Here, one frame is drawn in each of the
/// three layouts of "list view/mixed mode/single row slot" × three time points. As long as the
/// drawing can be completed without exception, it means that the coordinate conversion has not
/// crossed the boundary.
void main() {
  // The first sentence is short, the second sentence is long (will wrap), and the third sentence is normal; leave a pure timestamp line at the end.
  final lyrics = LyricParser.parse(
    '[00:01.00]First line\n'
    '[00:04.00]The second line is much longer and verifies wrapping at word boundaries\n'
    '[00:09.00]Third line',
  );

  const motionStyles = <LyricAnimationStyle>[
    LyricAnimationStyle.meteor,
    LyricAnimationStyle.drop,
    LyricAnimationStyle.burst,
    LyricAnimationStyle.cube,
    LyricAnimationStyle.punch,
    LyricAnimationStyle.wave,
  ];

  // 500ms = before the beginning of the sentence (fill.index == -1); 2000ms = halfway through the first sentence (some words have been sung,
  // There are words being sung, and the two states of "falling + waiting to fall" of meteor exist at the same time);
  // 9000ms = the second sentence is finished/the third sentence has just started.
  const positions = <Duration>[
    Duration(milliseconds: 500),
    Duration(milliseconds: 2000),
    Duration(milliseconds: 9000),
  ];

  test('immersive old settings are smoothly migrated to meteor, and the style pool overrides it', () {
    // The old version of "Immersive Giant Screen" was completely replaced by Meteor Fall: old users saved 'immersive',
    // It must be mapped to the new style and cannot be dropped back to the default (otherwise the style will be changed as soon as it is upgraded).
    expect(
      LyricAnimationStyle.fromName('immersive'),
      LyricAnimationStyle.meteor,
    );
    expect(LyricAnimationStyle.fromName('meteor'), LyricAnimationStyle.meteor);
    expect(kLyricMixedStylePool, contains(LyricAnimationStyle.meteor));
    // Deleted old styles cannot remain in the pool, nor can they be self-referential.
    expect(kLyricMixedStylePool.contains(LyricAnimationStyle.mixed), isFalse);
    expect(
      kLyricMixedStylePool.toSet().length,
      kLyricMixedStylePool.length,
      reason: 'No duplication is allowed in the pool',
    );
  });

  for (final style in [...motionStyles, LyricAnimationStyle.mixed]) {
    testWidgets('${style.name}: The list view is drawn frame by frame without throwing an exception.', (tester) async {
      for (final pos in positions) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 360,
                  height: 420,
                  child: LyricsViewWidget(
                    lyrics: lyrics,
                    position: pos,
                    accentColor: Colors.purple,
                    style: style,
                  ),
                ),
              ),
            ),
          ),
        );
        // Push a few more frames: the entry animation (burst/cube/punch) should span the initial frame.
        for (var i = 0; i < 3; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(tester.takeException(), isNull, reason: '${style.name} @ $pos');
      }
    });

    testWidgets('${style.name}: Drawing a single row of slots frame by frame does not throw an exception', (tester) async {
      for (final pos in positions) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 360,
                  height: 44,
                  child: SingleLineLyricSweep(
                    lyrics: lyrics,
                    position: pos,
                    accentColor: Colors.purple,
                    style: style,
                  ),
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 3; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(tester.takeException(), isNull, reason: '${style.name} @ $pos');
      }
    });
  }

  testWidgets('The ticker is released normally after active uninstallation.', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 360,
            height: 420,
            child: LyricsViewWidget(
              lyrics: lyrics,
              position: const Duration(milliseconds: 2000),
              accentColor: Colors.purple,
              style: LyricAnimationStyle.wave,
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  // The endTime of the last word is exactly equal to the end of the line (= the starting point of the next line). According to it, the last word will have to wait for the next sentence.
  // It doesn’t fall until you open your mouth - user feedback “It doesn’t fall until the last word / it doesn’t fall until the next sentence begins.”
  test('Meteor off-frame moment: the last word must be earlier than the end of the line, and should not be sung earlier than the original word', () {
    final lines = LyricParser.parse(
      '[00:01.00]First short line\n'
      '[00:04.00]The second line is much longer and verifies wrapping at word boundaries\n'
      '[00:09.00]Third line',
    );
    for (var i = 0; i < lines.length; i++) {
      final tl = buildLineTimeline(lines[i], lineEndForIndex(lines, i));
      final esc = meteorEscapeMs(tl);
      expect(esc.length, tl.graphemes.length);
      final lineEndMs = tl.lineEnd.inMilliseconds;
      // 1) The whole sentence is finished within this sentence: the last word must be earlier than the end of the line (otherwise it will fall into the next sentence).
      expect(esc.last, lessThan(lineEndMs), reason: 'The end character of line $i is not advanced');
      // 2) Do not start singing earlier than the character (otherwise the character will fly away before it is sung).
      for (var k = 0; k < tl.graphemes.length; k++) {
        expect(
          esc[k],
          greaterThanOrEqualTo(tl.graphemes[k].startTime.inMilliseconds),
          reason: 'The word $k in line $i is earlier than the start time',
        );
      }
      // 3) Strictly maintain order.
      for (var k = 1; k < esc.length; k++) {
        expect(esc[k], greaterThan(esc[k - 1]), reason: 'The order of row $i is not preserved');
      }
    }
  });
}
