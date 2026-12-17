import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/lyric_parser.dart';
import 'package:z3nf113/services/lyric_timeline.dart';

void main() {
  // The lineEnd of a line is usually the starting time of the next line, and the last period is silence between sentences, not singing.
  // If the endTime of the last word reaches lineEnd, all styles will have "the last word never ends": classic sweep
  // The last word of "" remains highlighted and enlarged until the next sentence begins, while the last word of "Falling Star" is pushed down by the next sentence.
  group('Leave blank at the end of the line: the last word must be sung within the sentence', () {
    test('Normal LRC (evenly divided across the row)', () {
      final lines = LyricParser.parse(
        '[00:01.00]First short line\n'
        '[00:04.00]Second, much longer lyric line\n'
        '[00:09.00]Third line',
      );
      for (var i = 0; i < lines.length; i++) {
        final tl = buildLineTimeline(lines[i], lineEndForIndex(lines, i));
        expect(tl.graphemes.isNotEmpty, isTrue);
        final last = tl.graphemes.last;
        expect(
          last.endTime.inMilliseconds,
          lessThan(tl.lineEnd.inMilliseconds),
          reason: 'The end word endTime of line $i reaches the end of the line (= the beginning of the next sentence)',
        );
        expect(
          last.endTime.inMilliseconds,
          greaterThan(last.startTime.inMilliseconds),
          reason: 'There is no time to sing at the end of line $i',
        );
      }
    });

    test('Word-for-word lyrics (the last word has no next word to end with)', () {
      final lines = LyricParser.parse(
        '[00:04.00]A[00:04.30]B[00:04.60]C[00:04.90]D\n'
        '[00:12.00]Next line',
      );
      final tl = buildLineTimeline(lines[0], lineEndForIndex(lines, 0));
      expect(tl.hasWordTimestamps, isTrue);
      final last = tl.graphemes.last;
      // The next line will come after 8 seconds; the last word should end when you finish singing (about 5.2 seconds).
      // Rather than being held up by silence between sentences until 12 seconds.
      expect(last.endTime.inMilliseconds, lessThan(6000));
      expect(last.endTime.inMilliseconds, lessThan(tl.lineEnd.inMilliseconds));
      expect(
        last.endTime.inMilliseconds,
        greaterThan(last.startTime.inMilliseconds),
      );
    });

    test('Even if the line length is extremely short, there is still time to sing the last word.', () {
      final line = LyricLine(
        timestamp: Duration(milliseconds: 1000),
        text: 'Short',
      );
      final tl = buildLineTimeline(line, const Duration(milliseconds: 1200));
      final last = tl.graphemes.last;
      expect(last.endTime.inMilliseconds, lessThanOrEqualTo(1200));
      expect(
        last.endTime.inMilliseconds,
        greaterThan(last.startTime.inMilliseconds),
      );
    });

    test('After the last word is sung, the filling status is advanced to "The entire line has been sung"', () {
      final lines = LyricParser.parse(
        '[00:01.00]First short line\n'
        '[00:04.00]Second, much longer lyric line\n'
        '[00:09.00]Third line',
      );
      final tl = buildLineTimeline(lines[1], lineEndForIndex(lines, 1));
      final lastEnd = tl.graphemes.last.endTime.inMilliseconds;
      final lineEndMs = tl.lineEnd.inMilliseconds;
      expect(lastEnd, lessThan(lineEndMs));

      // After the last word is sung and before the next line is spoken: the entire line should be in the "singed" state.
      // The last word no longer stays in the highlighted/enlarged state of "Singing".
      final probe = lastEnd + ((lineEndMs - lastEnd) ~/ 2);
      final fill = graphemeFillAt(tl, Duration(milliseconds: probe));
      expect(fill.index, tl.graphemes.length);
    });
  });
}
