import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'preferences_service.dart';

/// Single lyric word/word
class LyricWord {
  final Duration timestamp;
  final String text;

  LyricWord({required this.timestamp, required this.text});

  @override
  String toString() => 'LyricWord(${timestamp.inMilliseconds}ms: "$text")';
}

/// single line lyrics
class LyricLine {
  final Duration timestamp;
  final String text;
  final List<LyricWord>? words;

  LyricLine({
    required this.timestamp,
    required this.text,
    this.words,
  });

  bool get hasWordTimestamps => words != null && words!.isNotEmpty;

  @override
  String toString() => 'LyricLine(${timestamp.inMilliseconds}ms: $text)';
}

/// Timestamp matching information
class _TimestampMatch {
  final int start;
  final int end;
  final Duration duration;

  _TimestampMatch(this.start, this.end, this.duration);
}

/// LRC Lyrics parser
/// support:
/// - Traditional format: [00:12.34] Lyric text
/// - Multiple timestamps: [00:12.34][01:23.45] Repeat lyrics
/// - Verbatim timestamp (karaoke): [00:12.34]This [00:12.56] is [00:12.78] lyrics
/// - Enhanced LRC: [00:12.34]<00:12.34>This<00:12.56>is<00:12.78>lyrics
/// - Millisecond verbatim (KRC plain text variant): [795,4678]You (795,285) Li (1080,282) Lyrics
/// Line stamp [starting milliseconds, line duration milliseconds], word stamp (starting milliseconds, word duration milliseconds);
/// This format is common for FLAC/MP3 embedded lyrics exported from Kugou KRC plain text/soda music, etc.
/// - Metadata tags: [ti:], [ar:], [al:], [by:], [offset:]
class LyricParser {
  /// Square bracket timestamp: [mm:ss.xx] or [mm:ss.xxx]
  static final _bracketTimeRegex =
      RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]');

  /// Angle bracket timestamp: <mm:ss.xx> (Enhanced LRC verbatim format)
  static final _angleTimeRegex =
      RegExp(r'<(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?>');

  /// Millisecond-based row timestamp: [start milliseconds, row duration milliseconds] (KRC plain
  /// text variant)
  static final _msLineRegex = RegExp(r'\[(\d{1,7}),(\d{1,7})\]');

  /// Verbatim timestamp in milliseconds: word (start milliseconds, word duration milliseconds)
  static final _msWordRegex = RegExp(r'\((\d{1,7}),(\d{1,7})\)');

  /// Parse timestamp string as Duration
  static Duration _parseTimeStr(String minutes, String seconds, String? fraction) {
    final mins = int.parse(minutes);
    final secs = int.parse(seconds);
    final fracStr = fraction ?? '0';

    int frac;
    if (fracStr.length == 2) {
      frac = int.parse(fracStr) * 10; // Convert to milliseconds
    } else if (fracStr.length == 3) {
      frac = int.parse(fracStr);
    } else {
      frac = int.tryParse(fracStr) ?? 0;
    }

    return Duration(minutes: mins, seconds: secs, milliseconds: frac);
  }

  /// Find all square bracket timestamps in the original row
  static List<_TimestampMatch> _findAllBracketTimestamps(String line) {
    final result = <_TimestampMatch>[];
    for (final m in _bracketTimeRegex.allMatches(line)) {
      final dur = _parseTimeStr(m.group(1)!, m.group(2)!, m.group(3));
      result.add(_TimestampMatch(m.start, m.end, dur));
    }
    return result;
  }

  /// Find all angle bracket timestamps in the original row
  static List<_TimestampMatch> _findAllAngleTimestamps(String line) {
    final result = <_TimestampMatch>[];
    for (final m in _angleTimeRegex.allMatches(line)) {
      final dur = _parseTimeStr(m.group(1)!, m.group(2)!, m.group(3));
      result.add(_TimestampMatch(m.start, m.end, dur));
    }
    return result;
  }

  /// Clean all timestamp residue from text (safety net)
  static final _cleanupBracketRegex = RegExp(r'\[[^\]]*\]');
  static final _cleanupAngleRegex = RegExp(r'<[^>]*>');
  static String _cleanText(String text) {
    return text
        .replaceAll(_cleanupBracketRegex, '')
        .replaceAll(_cleanupAngleRegex, '')
        .trim();
  }

  /// Parse the contents of the LRC file and return a list of lyrics lines sorted by time.
  static List<LyricLine> parse(String content) {
    final lines = <LyricLine>[];
    int offsetMs = 0;

    for (final rawLine in content.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;

      final offsetMatch = RegExp(r'\[offset:\s*(-?\d+)\]').firstMatch(line);
      if (offsetMatch != null) {
        offsetMs = int.tryParse(offsetMatch.group(1)!) ?? 0;
        continue;
      }

      // Skip other metadata tags
      if (RegExp(r'^\[(ti|ar|al|by|length|re|ve):').hasMatch(line)) {
        continue;
      }

      // Millisecond verbatim format (KRC plaintext variant): [795,4678]you(795,285)leave(1080,282)...
      // Line stamp [start ms, line duration ms], word stamp (start ms, word duration ms), word text before the word stamp.
      final msLineMatches = _msLineRegex.allMatches(line).toList();
      if (msLineMatches.isNotEmpty) {
        final lineMs =
            int.parse(msLineMatches.first.group(1)!) + offsetMs;
        final firstStampEnd = msLineMatches.first.end;
        final wordMatches = _msWordRegex
            .allMatches(line)
            .where((w) => w.start >= firstStampEnd)
            .toList();

        if (wordMatches.isNotEmpty) {
          // Verbatim lines: Each "text before the word stamp" is the word corresponding to the stamp
          final words = <LyricWord>[];
          int prevEnd = firstStampEnd;
          for (final w in wordMatches) {
            if (w.start < prevEnd) continue;
            final wordText = _cleanText(line.substring(prevEnd, w.start));
            prevEnd = w.end;
            if (wordText.isEmpty) continue;
            words.add(LyricWord(
              timestamp: Duration(
                milliseconds: int.parse(w.group(1)!) + offsetMs,
              ),
              text: wordText,
            ));
          }
          // Remaining text at the end (after the last word stamp): merge into the last word
          final tail = _cleanText(line.substring(prevEnd));
          if (tail.isNotEmpty && words.isNotEmpty) {
            words[words.length - 1] = LyricWord(
              timestamp: words.last.timestamp,
              text: words.last.text + tail,
            );
          }
          if (words.isEmpty) continue;
          lines.add(LyricLine(
            timestamp: Duration(milliseconds: lineMs),
            text: words.map((w) => w.text).join(),
            words: words,
          ));
        } else {
          // Pure line stamp lines: [795,4678] Lyric text (no verbatim)
          final text = _cleanText(line);
          if (text.isEmpty) continue;
          lines.add(LyricLine(
            timestamp: Duration(milliseconds: lineMs),
            text: text,
          ));
        }
        continue;
      }

      // Find square bracket timestamp
      final bracketTimes = _findAllBracketTimestamps(line);
      if (bracketTimes.isEmpty) continue;

      // Find angle bracket timestamps (Enhanced LRC verbatim format)
      final angleTimes = _findAllAngleTimestamps(line);

      // Plain text: remove all timestamp tags (double cleaning ensures no residue)
      final rawText = _cleanText(line);

      if (rawText.isEmpty) continue;

      // Determine whether it is in verbatim format
      // Enhanced LRC (with angle brackets) must be verbatim
      // Pure square bracket format needs to differentiate: verbatim vs multiple timestamp lines
      // Verbatim: [00:01.00]This [00:01.50] is [00:02.00] song (timestamps are scattered throughout the text)
      // Multiple timestamp lines: [00:01.00][00:05.00]This is the lyrics (timestamps are consecutive at the beginning of the line)
      bool isWordByWord = false;
      if (angleTimes.isNotEmpty) {
        isWordByWord = true;
      } else if (bracketTimes.length > 1) {
        // Check if there is text between adjacent square bracket timestamps
        // A multi-timestamp line (not verbatim) if there is no text between all adjacent timestamps
        // If there is text, it is in verbatim format
        bool hasTextBetweenTimestamps = false;
        for (int i = 0; i < bracketTimes.length - 1; i++) {
          final textBetween = line
              .substring(bracketTimes[i].end, bracketTimes[i + 1].start)
              .trim();
          if (textBetween.isNotEmpty) {
            hasTextBetweenTimestamps = true;
            break;
          }
        }
        isWordByWord = hasTextBetweenTimestamps;
      }

      List<LyricWord>? words;

      if (isWordByWord) {
        if (angleTimes.isNotEmpty) {
          // Enhanced LRC Format:
          // Standard format: [mm:ss.xx] lines of text <mm:ss.xx> words <mm:ss.xx> words
          // Compact format: [mm:ss.xx]<mm:ss.xx>words<mm:ss.xx>words
          // Extract verbatim text after angle brackets
          words = <LyricWord>[];

          final allTimes = <_TimestampMatch>[
            ...bracketTimes,
            ...angleTimes,
          ]..sort((a, b) => a.start.compareTo(b.start));

          for (int i = 0; i < angleTimes.length; i++) {
            final ts = angleTimes[i];
            int textStart = ts.end;
            int textEnd = line.length;
            for (final t in allTimes) {
              // ⚠️Required >=: consecutive tags separated by zero characters (`<01:02.670><01:03.030>difficult`,
              // The end of the previous empty label is exactly equal to the start of the following label, use `>`
              // Will bypass the latter tag and wrap "difficult" into the word with the empty tag - two copies of the same word will be produced
              // (A repeated phrase, "There are three ways to be unfilial" is actually measured). >= When adjacent labels are immediately truncated: empty labels are output
              // Empty words are skipped below, and real word labels are normally single-copy.
              if (t.start >= textStart) {
                textEnd = t.start;
                break;
              }
            }
            final wordText = _cleanText(line.substring(textStart, textEnd));
            if (wordText.isNotEmpty) {
              words.add(LyricWord(
                timestamp: Duration(
                  milliseconds: ts.duration.inMilliseconds + offsetMs,
                ),
                text: wordText,
              ));
            }
          }
        } else {
          // Pure square bracket verbatim format:
          // Standard verbatim: [mm:ss.xx] words [mm:ss.xx] words [mm:ss.xx] words
          // Mixed line text + verbatim: [mm:ss.xx] line text [mm:ss.xx] words [mm:ss.xx] words
          // For mixed formats: if there is a complete line of text after the first timestamp (length > single word and subsequent timestamps are all single words),
          // Then skip the first text segment and start extracting verbatim from the second timestamp.
          words = <LyricWord>[];

          final wordTexts = <String>[];
          for (int i = 0; i < bracketTimes.length; i++) {
            final ts = bracketTimes[i];
            int textStart = ts.end;
            int textEnd = line.length;
            if (i + 1 < bracketTimes.length) {
              textEnd = bracketTimes[i + 1].start;
            }
            final wordText = _cleanText(line.substring(textStart, textEnd));
            wordTexts.add(wordText);
          }

          // Check whether it is a "line text + verbatim" mixed format:
          // The first text segment has length > 1, and all subsequent text segments have length <= 1 (or are quantitatively clearly verbatim)
          bool isMixedFormat = false;
          if (wordTexts.length >= 3 && wordTexts.first.length > 1) {
            final restAllSingleChar = wordTexts
                .skip(1)
                .every((w) => w.length <= 2); // Allow 2 characters (such as English words, numbers)
            final firstEqualsRestJoined =
                wordTexts.first == wordTexts.skip(1).join('');
            isMixedFormat = restAllSingleChar || firstEqualsRestJoined;
          }

          final startIdx = isMixedFormat ? 1 : 0;
          for (int i = startIdx; i < bracketTimes.length; i++) {
            final wordText = wordTexts[i];
            if (wordText.isNotEmpty) {
              words.add(LyricWord(
                timestamp: Duration(
                  milliseconds: bracketTimes[i].duration.inMilliseconds + offsetMs,
                ),
                text: wordText,
              ));
            }
          }
        }
      }

      // Line text in verbatim format: spliced from words, avoiding Enhanced LRC standard format
      // "Line text + verbatim text" are included in rawText at the same time, resulting in overlapping words
      final lineText = isWordByWord && words != null && words.isNotEmpty
          ? words.map((w) => w.text).join('')
          : rawText;

      // Multiple Timestamp Lines: Create a LyricLine for each timestamp (same text, different times)
      // Verbatim format: only use the first timestamp as the row timestamp
      if (isWordByWord) {
        final lyricLine = LyricLine(
          timestamp: Duration(
            milliseconds: bracketTimes.first.duration.inMilliseconds + offsetMs,
          ),
          text: lineText,
          words: words != null && words.isNotEmpty ? words : null,
        );
        _logParsedLine(line, bracketTimes, angleTimes, lineText, lyricLine);
        lines.add(lyricLine);
      } else {
        // Multiple timestamp rows: generate one row per timestamp
        for (final ts in bracketTimes) {
          final lyricLine = LyricLine(
            timestamp: Duration(
              milliseconds: ts.duration.inMilliseconds + offsetMs,
            ),
            text: rawText,
            words: null,
          );
          _logParsedLine(line, bracketTimes, angleTimes, rawText, lyricLine);
          lines.add(lyricLine);
        }
      }
    }

    lines.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    if (kDebugMode) {
      final wordByWordCount = lines.where((l) => l.hasWordTimestamps).length;
      debugPrint('[LrcParse] total=${lines.length} wordByWordLines=$wordByWordCount');
    }
    return lines;
  }

  /// Debug log output
  static void _logParsedLine(String line, List<_TimestampMatch> bracketTimes,
      List<_TimestampMatch> angleTimes, String rawText, LyricLine lyricLine) {
    if (!kDebugMode) return;
    final displayLine = line.length > 80 ? '${line.substring(0, 80)}...' : line;
    debugPrint('[LrcParse] line="$displayLine"');
    debugPrint('[LrcParse]   brackets=${bracketTimes.length} angles=${angleTimes.length} text="$rawText" wordByWord=${lyricLine.hasWordTimestamps}');
    if (lyricLine.hasWordTimestamps) {
      debugPrint('[LrcParse]   words=${lyricLine.words!.map((w) => '"${w.text}"@${w.timestamp.inMilliseconds}ms').join(', ')}');
    }
  }

  /// Load and parse LRC lyrics from file path
  static List<LyricLine>? loadFromFile(String lrcPath) {
    try {
      final file = File(lrcPath);
      if (!file.existsSync()) return null;
      final bytes = file.readAsBytesSync();
      String content;
      try {
        content = utf8.decode(bytes);
      } catch (_) {
        try {
          content = const Utf8Decoder(allowMalformed: true).convert(bytes);
        } catch (_) {
          content = systemEncoding.decode(bytes);
        }
      }
      final lines = parse(content);
      return lines.isEmpty ? null : lines;
    } catch (_) {
      return null;
    }
  }

  /// Automatically find the.lrc lyrics file with the same name based on the audio file path
  static ({List<LyricLine> lyrics, String sourcePath})? loadLyricForAudio(String audioPath) {
    try {
      final savedLrcPath = PreferencesService.getLyricMapping(audioPath);
      if (savedLrcPath != null) {
        final lyrics = loadFromFile(savedLrcPath);
        if (lyrics != null) return (lyrics: lyrics, sourcePath: savedLrcPath);
      }
    } catch (_) {}

    final dir = p.dirname(audioPath);
    final baseName = p.basenameWithoutExtension(audioPath);

    for (final ext in ['.lrc', '.LRC']) {
      final lrcPath = p.join(dir, '$baseName$ext');
      final lyrics = loadFromFile(lrcPath);
      if (lyrics != null) return (lyrics: lyrics, sourcePath: lrcPath);
    }

    try {
      final directory = Directory(dir);
      if (directory.existsSync()) {
        final baseLower = baseName.toLowerCase();
        for (final entry in directory.listSync(followLinks: false)) {
          if (entry is! File) continue;
          final entryName = p.basename(entry.path);
          final entryExt = p.extension(entryName).toLowerCase();
          if (entryExt != '.lrc') continue;
          final entryBase = p.basenameWithoutExtension(entryName);
          if (entryBase.toLowerCase() == baseLower) {
            final lyrics = loadFromFile(entry.path);
            if (lyrics != null) return (lyrics: lyrics, sourcePath: entry.path);
          }
        }
      }
    } catch (_) {}

    return null;
  }

  /// Automatically find the.lrc lyrics file with the same name based on the audio file path
  static List<LyricLine>? autoLoadForAudio(String audioPath) {
    return loadLyricForAudio(audioPath)?.lyrics;
  }

  /// Find the corresponding lyric line index based on the current playback position
  static int findCurrentLineIndex(List<LyricLine> lines, Duration position) {
    if (lines.isEmpty) return -1;
    final posMs = position.inMilliseconds;

    int left = 0;
    int right = lines.length - 1;
    int result = -1;

    while (left <= right) {
      final mid = (left + right) ~/ 2;
      if (lines[mid].timestamp.inMilliseconds <= posMs) {
        result = mid;
        left = mid + 1;
      } else {
        right = mid - 1;
      }
    }

    return result;
  }

  /// Find the current word index in the verbatim lyric line that should be highlighted
  static int findCurrentWordIndex(LyricLine line, Duration position) {
    if (!line.hasWordTimestamps) return -1;

    final posMs = position.inMilliseconds;
    final words = line.words!;

    for (int i = words.length - 1; i >= 0; i--) {
      if (words[i].timestamp.inMilliseconds <= posMs) {
        return i;
      }
    }

    return -1;
  }
}
