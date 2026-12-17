import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/lyric_parser.dart';

void main() {
  group('LyricParser word-by-word tests', () {
    test('Enhanced LRC format: [mm:ss.xx]<mm:ss.xx>Word<mm:ss.xx>Word', () {
      const content = '''
[ti:Test]
[00:01.00]<00:01.00>A<00:01.50>B<00:02.00>C<00:02.50>D
[00:04.00]<00:04.00>E<00:04.40>F<00:04.80>G
''';
      final lyrics = LyricParser.parse(content);

      // first line
      expect(lyrics[0].timestamp, Duration(milliseconds: 1000));
      expect(lyrics[0].text, 'ABCD');
      expect(lyrics[0].hasWordTimestamps, isTrue);
      expect(lyrics[0].words!.length, 4);
      expect(lyrics[0].words![0].text, 'A');
      expect(lyrics[0].words![0].timestamp, Duration(milliseconds: 1000));
      expect(lyrics[0].words![1].text, 'B');
      expect(lyrics[0].words![1].timestamp, Duration(milliseconds: 1500));
      expect(lyrics[0].words![2].text, 'C');
      expect(lyrics[0].words![2].timestamp, Duration(milliseconds: 2000));
      expect(lyrics[0].words![3].text, 'D');
      expect(lyrics[0].words![3].timestamp, Duration(milliseconds: 2500));

      // second line
      expect(lyrics[1].text, 'EFG');
      expect(lyrics[1].hasWordTimestamps, isTrue);
      expect(lyrics[1].words!.length, 3);
    });

    test('Pure bracket word-by-word: [mm:ss.xx]Word[mm:ss.xx]Word', () {
      const content = '''
[00:01.00]A[00:01.50]B[00:02.00]C[00:02.50]D
[00:04.00]E[00:04.40]F[00:04.80]G
''';
      final lyrics = LyricParser.parse(content);

      expect(lyrics[0].text, 'ABCD');
      expect(lyrics[0].hasWordTimestamps, isTrue);
      expect(lyrics[0].words!.length, 4);
      expect(lyrics[0].words![0].text, 'A');
      expect(lyrics[0].words![1].text, 'B');
      expect(lyrics[0].words![2].text, 'C');
      expect(lyrics[0].words![3].text, 'D');

      expect(lyrics[1].text, 'EFG');
      expect(lyrics[1].hasWordTimestamps, isTrue);
      expect(lyrics[1].words!.length, 3);
    });

    test('Normal line-by-line LRC should NOT have word timestamps', () {
      const content = '''
[00:01.00]This is the first lyric line
[00:05.00]This is the second lyric line
''';
      final lyrics = LyricParser.parse(content);

      expect(lyrics[0].text, 'This is the first lyric line');
      expect(lyrics[0].hasWordTimestamps, isFalse);
      expect(lyrics[0].words, isNull);

      expect(lyrics[1].text, 'This is the second lyric line');
      expect(lyrics[1].hasWordTimestamps, isFalse);
    });

    test('No timestamps leak into text', () {
      const content = '''
[00:01.00]<00:01.00>A<00:01.50>B<00:02.00>C<00:02.50>D
[00:04.00]A[00:04.40]B[00:04.80]C[00:05.20]D
[00:08.00]Plain lyric line
''';
      final lyrics = LyricParser.parse(content);

      // Ensure no timestamp text appears in line.text
      for (final line in lyrics) {
        expect(line.text.contains('['), isFalse, reason: 'text should not contain [');
        expect(line.text.contains(']'), isFalse, reason: 'text should not contain ]');
        expect(line.text.contains('<'), isFalse, reason: 'text should not contain <');
        expect(line.text.contains('>'), isFalse, reason: 'text should not contain >');
      }

      // Ensure no timestamp text appears in word.text
      for (final line in lyrics) {
        if (line.hasWordTimestamps) {
          for (final word in line.words!) {
            expect(word.text.contains('['), isFalse, reason: 'word should not contain [');
            expect(word.text.contains(']'), isFalse, reason: 'word should not contain ]');
            expect(word.text.contains('<'), isFalse, reason: 'word should not contain <');
            expect(word.text.contains('>'), isFalse, reason: 'word should not contain >');
            expect(word.text.contains(':'), isFalse, reason: 'word should not contain :');
            expect(word.text.contains('.'), isFalse, reason: 'word should not contain .');
          }
        }
      }
    });

    test('findCurrentWordIndex returns correct index', () {
      const content = '''
[00:01.00]<00:01.00>A<00:01.50>B<00:02.00>C<00:02.50>D
''';
      final lyrics = LyricParser.parse(content);
      final line = lyrics[0];

      expect(LyricParser.findCurrentWordIndex(line, Duration(milliseconds: 0)), -1);
      expect(LyricParser.findCurrentWordIndex(line, Duration(milliseconds: 1000)), 0);
      expect(LyricParser.findCurrentWordIndex(line, Duration(milliseconds: 1499)), 0);
      expect(LyricParser.findCurrentWordIndex(line, Duration(milliseconds: 1500)), 1);
      expect(LyricParser.findCurrentWordIndex(line, Duration(milliseconds: 2000)), 2);
      expect(LyricParser.findCurrentWordIndex(line, Duration(milliseconds: 2500)), 3);
      expect(LyricParser.findCurrentWordIndex(line, Duration(milliseconds: 3000)), 3);
    });

    test('No duplicate words: multi-bracket line with Enhanced LRC', () {
      // Multiple Timestamp Row + Enhanced LRC: [00:01.00][00:05.00]<00:01.00>This<00:01.50> is
      const content = '''
[00:01.00][00:05.00]<00:01.00>A<00:01.50>B<00:02.00>C<00:02.50>D
''';
      final lyrics = LyricParser.parse(content);

      // Enhanced LRC takes precedence and only generates 1 row (using the first timestamp)
      expect(lyrics.length, 1);

      // Verify there are no overlapping words
      final line = lyrics[0];
      expect(line.hasWordTimestamps, isTrue);
      final wordTexts = line.words!.map((w) => w.text).toList();
      for (int i = 1; i < wordTexts.length; i++) {
        expect(wordTexts[i], isNot(wordTexts[i - 1]),
            reason: 'Found double word: "$wordTexts" in position $i');
      }
      expect(wordTexts, ['A', 'B', 'C', 'D']);
    });

    test('No duplicate words: adjacent same timestamps', () {
      // Adjacent identical timestamps: [00:01.00] This [00:01.00] is
      const content = '''
[00:01.00]A[00:01.00]B[00:01.00]C
''';
      final lyrics = LyricParser.parse(content);

      expect(lyrics.length, 1);
      final line = lyrics[0];
      expect(line.hasWordTimestamps, isTrue);
      final wordTexts = line.words!.map((w) => w.text).toList();
      expect(wordTexts, ['A', 'B', 'C']);
    });

    test('No duplicate words: space between words', () {
      // There are spaces between words
      const content = '''
[00:01.00]A [00:01.50]B [00:02.00]C
''';
      final lyrics = LyricParser.parse(content);

      expect(lyrics.length, 1);
      final line = lyrics[0];
      expect(line.hasWordTimestamps, isTrue);
      final wordTexts = line.words!.map((w) => w.text).toList();
      // Spaces should be trimmed out
      expect(wordTexts, ['A', 'B', 'C']);
    });

    test('No duplicate words: "we" should not become "we"', () {
      // Simulate the word duplication scenario reported by users: the last word is repeated
      const content = '''
[00:01.00]<00:01.00>W<00:01.50>e
''';
      final lyrics = LyricParser.parse(content);
      expect(lyrics.length, 1);
      final line = lyrics[0];
      expect(line.text, 'We');
      expect(line.hasWordTimestamps, isTrue);
      final wordTexts = line.words!.map((w) => w.text).toList();
      expect(wordTexts, ['W', 'e']);
      // Verbatim splice should equal line text
      expect(wordTexts.join(), line.text);
    });

    test('No duplicate words: "Ring the doorbell by yourself" should not duplicate chars', () {
      // Reported by simulated users: Ring the doorbell by yourself → Ring the doorbell by yourself
      const content = '''
[00:01.00]<00:01.00>C<00:01.20>h<00:01.40>i<00:01.60>m<00:01.80>e
''';
      final lyrics = LyricParser.parse(content);
      expect(lyrics.length, 1);
      final line = lyrics[0];
      expect(line.text, 'Chime');
      expect(line.hasWordTimestamps, isTrue);
      final wordTexts = line.words!.map((w) => w.text).toList();
      expect(wordTexts, ['C', 'h', 'i', 'm', 'e']);
      expect(wordTexts.join(), line.text);
    });

    test('No duplicate words: pure bracket format single line', () {
      // Pure square bracket verbatim format
      const content = '''
[00:01.00]W[00:01.50]e
''';
      final lyrics = LyricParser.parse(content);
      expect(lyrics.length, 1);
      final line = lyrics[0];
      expect(line.text, 'We');
      expect(line.hasWordTimestamps, isTrue);
      final wordTexts = line.words!.map((w) => w.text).toList();
      expect(wordTexts, ['W', 'e']);
      expect(wordTexts.join(), line.text);
    });

    test('No duplicate words: Enhanced LRC standard format (line text + word timestamps)', () {
      // Standard Enhanced LRC Format: [time] Complete line of text <time> words <time> words
      // Both line text and verbatim text are included, rawText will have overlapping words, but line.text should be spliced from words
      const content = '''
[00:01.00]We<00:01.00>W<00:01.50>e
''';
      final lyrics = LyricParser.parse(content);
      expect(lyrics.length, 1);
      final line = lyrics[0];
      expect(line.text, 'We');
      expect(line.hasWordTimestamps, isTrue);
      final wordTexts = line.words!.map((w) => w.text).toList();
      expect(wordTexts, ['W', 'e']);
      expect(wordTexts.join(), line.text);
    });

    test('No duplicate words: pure bracket mixed format (line text + word timestamps)', () {
      // Pure square bracket mixed format: [time]Full line text[time]Word[time]Word
      // The first text segment is a complete line of text, followed by verbatim
      const content = '''
[00:01.00]We[00:01.00]W[00:01.50]e
''';
      final lyrics = LyricParser.parse(content);
      expect(lyrics.length, 1);
      final line = lyrics[0];
      expect(line.text, 'We');
      expect(line.hasWordTimestamps, isTrue);
      final wordTexts = line.words!.map((w) => w.text).toList();
      expect(wordTexts, ['W', 'e']);
      expect(wordTexts.join(), line.text);
    });

    test('No duplicate words: mixed format with 5 chars', () {
      // Simulate the "ring the doorbell by yourself" scenario reported by users
      const content = '''
[00:01.00]Chime[00:01.00]C[00:01.20]h[00:01.40]i[00:01.60]m[00:01.80]e
''';
      final lyrics = LyricParser.parse(content);
      expect(lyrics.length, 1);
      final line = lyrics[0];
      expect(line.text, 'Chime');
      expect(line.hasWordTimestamps, isTrue);
      final wordTexts = line.words!.map((w) => w.text).toList();
      expect(wordTexts, ['C', 'h', 'i', 'm', 'e']);
      expect(wordTexts.join(), line.text);
    });

    test('Pure bracket word-by-word should NOT be treated as mixed format', () {
      // Standard verbatim format (the first word is a single word) should not be mistaken for mixed format
      const content = '''
[00:01.00]A[00:01.50]B[00:02.00]C[00:02.50]D
''';
      final lyrics = LyricParser.parse(content);
      expect(lyrics.length, 1);
      final line = lyrics[0];
      expect(line.text, 'ABCD');
      expect(line.hasWordTimestamps, isTrue);
      final wordTexts = line.words!.map((w) => w.text).toList();
      expect(wordTexts, ['A', 'B', 'C', 'D']);
      expect(wordTexts.join(), line.text);
    });

    test('Words with multi-byte characters should work correctly', () {
      // Verbatim format of multi-character "words" such as English/numbers
      const content = '''
[00:01.00]Hello World<00:01.00>Hello<00:01.50> World
''';
      final lyrics = LyricParser.parse(content);
      expect(lyrics.length, 1);
      final line = lyrics[0];
      expect(line.hasWordTimestamps, isTrue);
      final wordTexts = line.words!.map((w) => w.text).toList();
      expect(wordTexts.join(), line.text);
    });

    test('Verify words text matches line text for Enhanced LRC', () {
      const content = '''
[00:01.00]<00:01.00>A<00:01.50>B<00:02.00>C<00:02.50>D
[00:04.00]<00:04.00>E<00:04.40>F<00:04.80>G
''';
      final lyrics = LyricParser.parse(content);

      for (final line in lyrics) {
        if (line.hasWordTimestamps) {
          final wordsText = line.words!.map((w) => w.text).join('');
          expect(wordsText, line.text,
              reason: 'The spliced text word for word should be consistent with the entire line of text');
        }
      }
    });
  });
}
