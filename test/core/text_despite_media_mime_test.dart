import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/core/utils.dart';

/// Format determination of "the content is text, but MIME looks like audio and video" (GitHub issue
/// #43).
///
/// This set of tests locks the two types of boundaries, and any looseness on either side will directly become a user-visible bug:
/// - **Missed**: `.m3u` cannot be recognized ⇒ Click on the playlist and drop into the audio player, and "Open with →
/// This application is opened" and because it has been "successfully opened", the type selector is no longer displayed ⇒ The user can only change the suffix first
/// Change it to `.txt` and then change it back;
/// - **accidental injury**: Convert real audio (`.mp3` / `.flac`) to text ⇒ Click the song to enter the text editor.
void main() {
  group('isTextDespiteMediaMime (text format, MIME but like audio and video)', () {
    test('playlist → true', () {
      expect(FileUtils.isTextDespiteMediaMime('a.m3u'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.m3u8'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.pls'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.asx'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.ram'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.xspf'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.wpl'), isTrue);
    });

    test('subtitles / lyrics / cuesheet → true', () {
      expect(FileUtils.isTextDespiteMediaMime('a.srt'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.vtt'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.sbv'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.ass'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.ssa'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.lrc'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.cue'), isTrue);
    });

    test('Case insensitive', () {
      expect(FileUtils.isTextDespiteMediaMime('MyList.M3U'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.SrT'), isTrue);
    });

    test('IM appending a suffix does not affect the judgment (`a.m3u.1` is still a playlist)', () {
      expect(FileUtils.isTextDespiteMediaMime('a.m3u.1'), isTrue);
      expect(FileUtils.isTextDespiteMediaMime('a.srt.12'), isTrue);
    });

    test('Truesound view → false (never plug media files into a text editor)', () {
      expect(FileUtils.isTextDespiteMediaMime('a.mp3'), isFalse);
      expect(FileUtils.isTextDespiteMediaMime('a.flac'), isFalse);
      expect(FileUtils.isTextDespiteMediaMime('a.mp4'), isFalse);
      expect(FileUtils.isTextDespiteMediaMime('a.mkv'), isFalse);
      expect(FileUtils.isTextDespiteMediaMime('a.jpg'), isFalse);
      expect(FileUtils.isTextDespiteMediaMime('a.png'), isFalse);
    });

    test('Normal text / unknown format → false (leave it to isTextOrCode)', () {
      expect(FileUtils.isTextDespiteMediaMime('a.txt'), isFalse);
      expect(FileUtils.isTextDespiteMediaMime('a.ini'), isFalse);
      expect(FileUtils.isTextDespiteMediaMime('a.bin'), isFalse);
      expect(FileUtils.isTextDespiteMediaMime('noext'), isFalse);
    });

    test('The name contains.m3u but does not end with that extension → false', () {
      expect(FileUtils.isTextDespiteMediaMime('a.m3u.txt'), isFalse);
      expect(FileUtils.isTextDespiteMediaMime('m3u'), isFalse);
    });
  });

  group('canOpenAsText (whether to give "Open with text editor" entry)', () {
    test('playlist/subtitles → true (core scene from issue #43)', () {
      expect(FileUtils.canOpenAsText('a.m3u'), isTrue);
      expect(FileUtils.canOpenAsText('a.m3u8'), isTrue);
      expect(FileUtils.canOpenAsText('a.srt'), isTrue);
      expect(FileUtils.canOpenAsText('a.lrc'), isTrue);
    });

    test('normal text / configuration / unknown format → true', () {
      expect(FileUtils.canOpenAsText('a.txt'), isTrue);
      expect(FileUtils.canOpenAsText('a.ini'), isTrue);
      expect(FileUtils.canOpenAsText('a.log'), isTrue);
      expect(FileUtils.canOpenAsText('README'), isTrue);
      expect(FileUtils.canOpenAsText('a.bin'), isTrue);
    });

    test('Picture, audio and video → false (has a stronger dedicated viewer)', () {
      expect(FileUtils.canOpenAsText('a.mp3'), isFalse);
      expect(FileUtils.canOpenAsText('a.flac'), isFalse);
      expect(FileUtils.canOpenAsText('a.mp4'), isFalse);
      expect(FileUtils.canOpenAsText('a.mkv'), isFalse);
      expect(FileUtils.canOpenAsText('a.jpg'), isFalse);
      expect(FileUtils.canOpenAsText('a.png'), isFalse);
    });

    test('compressed package → false', () {
      expect(FileUtils.canOpenAsText('a.zip'), isFalse);
      expect(FileUtils.canOpenAsText('a.7z'), isFalse);
      expect(FileUtils.canOpenAsText('a.tar.gz'), isFalse);
    });

    test('The appended suffix of IM is also judged according to the normalized name.', () {
      expect(FileUtils.canOpenAsText('a.m3u.1'), isTrue);
      expect(FileUtils.canOpenAsText('a.mp3.1'), isFalse);
      expect(FileUtils.canOpenAsText('a.jpg.2'), isFalse);
    });
  });

  group('Type system consistency: playlists/subtitles are text, not audio', () {
    // This set of fixes to lock in "MIME misjudgments seeping into all layers of the UI" (a descendant of issue #43):
    // Click to open the text editor, and the icons, colors, categories, and thumbnail extraction must also be calculated as text.

    test('isAudio → false (MIME of.m3u is audio/x-mpegurl, so the note icon was displayed)', () {
      expect(FileUtils.isAudio('a.m3u'), isFalse);
      expect(FileUtils.isAudio('a.m3u8'), isFalse);
      expect(FileUtils.isAudio('a.pls'), isFalse);
      expect(FileUtils.isAudio('a.srt'), isFalse);
      expect(FileUtils.isAudio('a.lrc'), isFalse);
      expect(FileUtils.isAudio('a.cue'), isFalse);
      expect(FileUtils.isAudio('MyList.M3U'), isFalse);
      expect(FileUtils.isAudio('a.m3u.1'), isFalse);
    });

    test('isAudio does not accidentally damage the real audio', () {
      expect(FileUtils.isAudio('a.mp3'), isTrue);
      expect(FileUtils.isAudio('a.flac'), isTrue);
      expect(FileUtils.isAudio('a.wav'), isTrue);
      expect(FileUtils.isAudio('a.m4a'), isTrue);
      expect(FileUtils.isAudio('a.ogg'), isTrue);
      expect(FileUtils.isAudio('a.aac'), isTrue);
      expect(FileUtils.isAudio('a.opus'), isTrue);
      expect(FileUtils.isAudio('a.wma'), isTrue);
      expect(FileUtils.isAudio('a.amr'), isTrue);
      expect(FileUtils.isAudio('a.mid'), isTrue);
      expect(FileUtils.isAudio('a.midi'), isTrue);
    });

    test('isTextOrCode → true (icon/color goes through the text path)', () {
      expect(FileUtils.isTextOrCode('a.m3u'), isTrue);
      expect(FileUtils.isTextOrCode('a.m3u8'), isTrue);
      expect(FileUtils.isTextOrCode('a.ass'), isTrue);
      expect(FileUtils.isTextOrCode('a.vtt'), isTrue);
    });

    test('isDocument → true (the list takes the document icon branch, no longer falling into the question mark)', () {
      expect(FileUtils.isDocument('a.m3u'), isTrue);
      expect(FileUtils.isDocument('a.m3u8'), isTrue);
      expect(FileUtils.isDocument('a.srt'), isTrue);
      expect(FileUtils.isDocument('a.lrc'), isTrue);
    });

    test('isDocument does not accidentally receive pictures, audio and video/compressed packages/installation packages', () {
      expect(FileUtils.isDocument('a.mp3'), isFalse);
      expect(FileUtils.isDocument('a.mp4'), isFalse);
      expect(FileUtils.isDocument('a.jpg'), isFalse);
      expect(FileUtils.isDocument('a.zip'), isFalse);
      expect(FileUtils.isDocument('a.apk'), isFalse);
    });

    test('Icons have the same origin as.txt (text icons, not musical notes)', () {
      expect(FileUtils.getIconForFile('a.m3u'), Icons.description_outlined);
      expect(
        FileUtils.getIconForFile('a.m3u'),
        FileUtils.getIconForFile('a.txt'),
      );
      expect(
        FileUtils.getIconForFile('a.m3u'),
        isNot(FileUtils.getIconForFile('a.mp3')),
      );
    });

    test('Corner display extension (M3U / M3U8 / SRT)', () {
      expect(FileUtils.getDocumentTypeLabel('a.m3u'), 'M3U');
      expect(FileUtils.getDocumentTypeLabel('a.m3u8'), 'M3U8');
      expect(FileUtils.getDocumentTypeLabel('a.srt'), 'SRT');
    });
  });
}
