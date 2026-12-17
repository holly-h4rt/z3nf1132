import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'lyric_parser.dart';

/// Embedded lyrics extraction from audio files (pure Dart implementation, no third-party
/// dependencies).
///
/// Supported container/label formats:
/// - MP3 (and WAV with ID3v2): USLT/ULT of ID3v2.2/2.3/2.4 (text with LRC
/// The timestamp is parsed according to synchronized lyrics) and SYLT/SLT (binary synchronized lyrics, converted to LRC and then parsed)
/// - FLAC: `LYRICS` / `UNSYNCEDLYRICS` fields of Vorbis Comment
/// - OGG / OPUS: Vorbis Comment field in `vorbis` / `OpusTags` header
/// - M4A / MP4: `©lyr` atom in `ilst` metadata
/// - APEv2 (.ape and part MP3): `Lyrics` field
///
/// Design constraints:
/// - Only parse synchronized lyrics with timestamp (LRC text or SYLT). Most Chinese players
/// (QQ Music/NetEase Cloud, etc.) What is written into USLT/©lyr is LRC text, covering mainstream scenarios.
/// Plain text (unsynchronized) embedded lyrics are not displayed for the time being - the lyrics view is line-by-line timeline driven and cannot
/// Correctly highlighted, return null at this time to let the upper layer perform online search.
/// - Only read the label area of the file header (ID3 according to the declared length, FLAC/MP4 according to chunk positioning,
/// OGG only scans the first 512KB, APE only reads the tail), and does not read the entire audio data.
/// - The caller should call it in background isolate (the time consuming is mainly the byte reading and decoding of the label area).
class EmbeddedLyricsService {
  /// The maximum number of bytes of the ID3 tag that can be read (it may reach several MB when
  /// album cover is included, and any excess is considered an exception).
  static const int _maxId3Bytes = 8 << 20; // 8 MB

  /// OGG / OPUS Head scan window.
  static const int _maxOggScanBytes = 512 << 10; // 512 KB

  /// WAV within ID3 chunk scan window.
  static const int _maxWavScanBytes = 1 << 20; // 1 MB

  /// Extract embedded lyrics. No embedded lyrics/returns null if cannot be parsed.
  ///
  /// Must be called in a non-main isolate (with synchronous file IO internally).
  static List<LyricLine>? extractSync(String audioPath) {
    try {
      final file = File(audioPath);
      if (!file.existsSync()) return null;
      final raf = file.openSync();
      try {
        final length = raf.lengthSync();
        if (length < 16) return null;

        // ── Use magic numbers to identify containers and extract candidate lyric text ──
        final texts = <String>[];

        // 1) ID3v2 (MP3 is in the file header; WAV is embedded in the chunk and will be scanned later)
        final id3Texts = _readId3v2(raf, offset: 0);
        if (id3Texts != null) texts.addAll(id3Texts);

        // Part FLAC / OGG will be inserted into the file header by the marking tool ID3: the real audio header
        // After ID3, the magic number recognition must start from the end of the tag, otherwise fLaC/OggS will not match.
        final dataStart = _id3TagEnd(raf);

        // 2) FLAC / OGG / MP4 / APE magic number recognition (continues even when ID3 exists, it is not uncommon for dual tags to coexist)
        final head = _readAt(raf, dataStart, 64);
        if (_startsWith(head, [0x66, 0x4C, 0x61, 0x43])) {
          // "fLaC"
          final t = _readFlac(raf, start: dataStart);
          if (t != null) texts.addAll(t);
        } else if (_startsWith(head, [0x4F, 0x67, 0x67, 0x53])) {
          // "OggS"
          final t = _readOgg(raf, start: dataStart);
          if (t != null) texts.addAll(t);
        } else if (length > 12 && _equalsAt(head, 4, 'ftyp')) {
          // MP4 / M4A: Bytes 4-7 are 'ftyp'
          final t = _readMp4(raf, start: dataStart);
          if (t != null) texts.addAll(t);
        } else if (_startsWith(head, [0x4D, 0x41, 0x43, 0x20])) {
          // "MAC " → Monkey's Audio, usually with APEv2 tail tag
          final t = _readApeV2(raf, length);
          if (t != null) texts.addAll(t);
        }

        // 3) There is no ID3 and it is MP3 (may only have APEv2 tail tag) or WAV (ID3 chunk is hidden in the data area)
        if (texts.isEmpty) {
          final isMp3 = _isMp3FrameSync(head) || (id3Texts != null);
          if (isMp3) {
            final t = _readApeV2(raf, length);
            if (t != null) texts.addAll(t);
          }
          if (texts.isEmpty && _startsWith(head, [0x52, 0x49, 0x46, 0x46])) {
            // "RIFF" → WAV: Scan embedded ID3 chunk
            final t = _readWavId3(raf);
            if (t != null) texts.addAll(t);
          }
        }

        if (texts.isEmpty) return null;

        // ── Parsing: Prioritize text containing LRC timestamp ──
        for (final text in texts) {
          if (text.isEmpty) continue;
          if (_hasLrcTimestamps(text)) {
            final lines = LyricParser.parse(text);
            if (lines.isNotEmpty) return lines;
          }
        }
        return null;
      } finally {
        raf.closeSync();
      }
    } catch (_) {
      return null;
    }
  }

  /// Real machine diagnosis: Returns the reason why the embedded lyrics are missed (only called
  /// once when loading fails). Reuse the same magic number recognition/tag reading path as
  /// [extractSync] to facilitate locating whether "the path is not readable", "the container is not
  /// recognized", "no lyrics tag" or "the tag text format does not match".
  static String diagnoseSync(String audioPath) {
    try {
      final file = File(audioPath);
      if (!file.existsSync()) return 'File not found ($audioPath)';
      final raf = file.openSync();
      try {
        final length = raf.lengthSync();
        final dataStart = _id3TagEnd(raf);
        final head = _readAt(raf, dataStart, 64);
        final magicBytes = head.take(4).toList();
        final magic = String.fromCharCodes(
          magicBytes.map((b) => (b >= 32 && b < 127) ? b : 46),
        );
        final texts = <String>[];
        final id3 = _readId3v2(raf, offset: 0);
        if (id3 != null) texts.addAll(id3);
        if (_startsWith(head, [0x66, 0x4C, 0x61, 0x43])) {
          final t = _readFlac(raf, start: dataStart);
          if (t != null) texts.addAll(t);
        } else if (_startsWith(head, [0x4F, 0x67, 0x67, 0x53])) {
          final t = _readOgg(raf, start: dataStart);
          if (t != null) texts.addAll(t);
        } else if (length > 12 && _equalsAt(head, 4, 'ftyp')) {
          final t = _readMp4(raf, start: dataStart);
          if (t != null) texts.addAll(t);
        }
        if (texts.isEmpty) {
          return 'magic=$magic(${magicBytes.join(',')}) no lyrics tag size=$length';
        }
        final nl = String.fromCharCode(10);
        final sb = StringBuffer('magic=$magic candidates=${texts.length}');
        for (final t in texts.take(2)) {
          final preview = (t.length > 60 ? t.substring(0, 60) : t)
              .replaceAll(nl, ' ');
          sb.write(' | len=${t.length} timestamps=${_hasLrcTimestamps(t)} preview=$preview');
        }
        return sb.toString();
      } finally {
        raf.closeSync();
      }
    } catch (e) {
      return 'Error: $e';
    }
  }

  /// Read basic audio tags (title/artist) for fallback display and online lyrics search when
  /// MediaStore is not included or missing. Container identification logic is consistent with
  /// [extractSync].
  ///
  /// Must be called in a non-main isolate (with synchronous file IO internally). Returns null if no
  /// tags are available.
  static ({String? title, String? artist})? readTagsSync(String audioPath) {
    try {
      final file = File(audioPath);
      if (!file.existsSync()) return null;
      final raf = file.openSync();
      try {
        final length = raf.lengthSync();
        if (length < 16) return null;

        final tags = <String, String>{};

        // 1) File header ID3v2 (MP3; ID3 in the chunk of WAV, see RIFF branch below)
        _readId3v2(raf, offset: 0, tags: tags);

        // FLAC / OGG The head may be blocked ID3, the magic number recognition starts from the end of the tag
        final dataStart = _id3TagEnd(raf);
        final head = _readAt(raf, dataStart, 64);
        if (_startsWith(head, [0x66, 0x4C, 0x61, 0x43])) {
          // "fLaC"
          _readFlac(raf, start: dataStart, tags: tags);
        } else if (_startsWith(head, [0x4F, 0x67, 0x67, 0x53])) {
          // "OggS"
          _readOgg(raf, start: dataStart, tags: tags);
        } else if (length > 12 && _equalsAt(head, 4, 'ftyp')) {
          // MP4 / M4A
          _readMp4Tags(raf, start: dataStart, tags: tags);
        } else if (_startsWith(head, [0x52, 0x49, 0x46, 0x46])) {
          // "RIFF" → WAV: Scan embedded ID3 chunk
          _readWavId3(raf, tags);
        }

        // 2) APEv2 tail tag is hidden (MP3 / Monkey's Audio common)
        if (!tags.containsKey('artist') || !tags.containsKey('title')) {
          final apeTags = <String, String>{};
          _readApeV2(raf, length, apeTags);
          for (final e in apeTags.entries) {
            tags.putIfAbsent(e.key, () => e.value);
          }
        }

        final title = _cleanTag(tags['title']);
        final artist = _cleanTag(tags['artist'] ?? tags['albumartist']);
        if (title == null && artist == null) return null;
        return (title: title, artist: artist);
      } finally {
        raf.closeSync();
      }
    } catch (_) {
      return null;
    }
  }

  /// Tag value cleaning: remove string terminators and leading and trailing blanks, and empty
  /// strings are normalized to null.
  static String? _cleanTag(String? raw) {
    if (raw == null) return null;
    final v = raw.replaceAll('\x00', '').trim();
    return v.isEmpty ? null : v;
  }

  // ════════════════════════ ID3v2 ════════════════════════

  /// Parses the ID3v2 tag at file offset [offset], returning USLT/SYLT candidate text. Returns null
  /// if ID3 does not exist. When passing in [tags], basic text frames are also collected (TPE1/TP1
  /// → artist, TIT2/TT2 → title, the first one takes effect).
  static List<String>? _readId3v2(RandomAccessFile raf,
      {int offset = 0, Map<String, String>? tags}) {
    try {
      final header = _readAt(raf, offset, 10);
      if (header.length < 10) return null;
      if (!_equalsAscii(header, 0, 'ID3')) return null;

      final major = header[3];
      final flags = header[5];
      final tagSize = _synchsafe(header, 6); // Without 10-byte header
      if (tagSize <= 0 || tagSize > _maxId3Bytes) return null;

      final body = _readAt(raf, offset + 10, tagSize);
      if (body.length < tagSize) return null;

      // Global desync (common in v2.3): FF 00 → FF
      Uint8List data = (flags & 0x80) != 0 ? _deUnsync(body) : body;
      int pos = 0;

      // Extension header: skip
      if ((flags & 0x40) != 0) {
        if (major == 3) {
          if (data.length < 4) return null;
          final extSize = _be32(data, 0);
          pos += extSize + 4;
        } else if (major == 4) {
          if (data.length < 4) return null;
          pos += _synchsafe(data, 0);
        }
      }

      final texts = <String>[];
      final idLen = major <= 2 ? 3 : 4;
      final sizeLen = major <= 2 ? 3 : 4;

      while (pos + idLen + sizeLen <= data.length) {
        final id = String.fromCharCodes(data.sublist(pos, pos + idLen));
        if (id.isEmpty || !_isPrintableId(id)) break; // Enter padding

        int frameSize;
        int fpos = pos + idLen;
        if (major <= 2) {
          frameSize = (data[fpos] << 16) | (data[fpos + 1] << 8) | data[fpos + 2];
          fpos += 3;
        } else if (major == 4) {
          frameSize = _synchsafe(data, fpos);
          fpos += 4;
        } else {
          frameSize = _be32(data, fpos);
          fpos += 4;
        }

        int frameFlags = 0;
        if (major >= 3) {
          if (fpos + 2 > data.length) break;
          frameFlags = (data[fpos] << 8) | data[fpos + 1];
          fpos += 2;
        }
        if (frameSize <= 0 ||
            fpos + frameSize > data.length ||
            frameSize > _maxId3Bytes) {
          break;
        }

        Uint8List content = data.sublist(fpos, fpos + frameSize);
        // v2.4 Frame level desynchronization
        if (major == 4 && (frameFlags & 0x02) != 0) {
          content = _deUnsync(content);
        }

        final isLyricsText = id == 'USLT' || id == 'ULT';
        final isSynced = id == 'SYLT' || id == 'SLT';
        if (isLyricsText) {
          final t = _parseUslt(content);
          if (t != null) texts.add(t);
        } else if (isSynced) {
          final t = _parseSylt(content);
          if (t != null) texts.add(t);
        } else if (tags != null) {
          // Text frames: v2.2 uses 3 character ID, v2.3+ uses 4 character ID
          final isArtistFrame =
              id == 'TPE1' || (major <= 2 && id == 'TP1');
          final isTitleFrame =
              id == 'TIT2' || (major <= 2 && id == 'TT2');
          if (isArtistFrame && !tags.containsKey('artist')) {
            final t = _parseId3TextFrame(content);
            if (t != null) tags['artist'] = t;
          } else if (isTitleFrame && !tags.containsKey('title')) {
            final t = _parseId3TextFrame(content);
            if (t != null) tags['title'] = t;
          }
        }
        pos = fpos + frameSize;
      }
      return texts.isEmpty ? null : texts;
    } catch (_) {
      return null;
    }
  }

  /// USLT: encoding(1) + language(3) + descriptor(null terminated) + lyric text.
  static String? _parseUslt(Uint8List b) {
    try {
      if (b.length < 5) return null;
      final enc = b[0];
      int pos = 4; // Skip encoding + language
      // descriptor is null terminated by encoding width
      final wide = enc == 1 || enc == 2;
      if (wide) {
        while (pos + 1 < b.length && !(b[pos] == 0 && b[pos + 1] == 0)) {
          pos += 2;
        }
        pos += 2;
      } else {
        while (pos < b.length && b[pos] != 0) {
          pos++;
        }
        pos += 1;
      }
      if (pos >= b.length) return null;
      final text = _decodeText(b.sublist(pos), enc);
      return (text == null || text.trim().isEmpty) ? null : text;
    } catch (_) {
      return null;
    }
  }

  /// ID3 Text frames (TPE1/TIT2 etc.): encoding(1) + text (possibly with null terminator).
  static String? _parseId3TextFrame(Uint8List b) {
    try {
      if (b.isEmpty) return null;
      final text = _decodeText(b.sublist(1), b[0]);
      if (text == null) return null;
      return text.split('\x00').first.trim();
    } catch (_) {
      return null;
    }
  }

  /// SYLT: encoding(1) + language(3) + time format(1) + content type(1) + descriptor(null
  /// terminated) + N groups [text(null terminated) + timestamp(4B)]. Convert to LRC text and return
  /// (time format 2 = milliseconds; 1 = MPEG frame, if no frame information cannot be converted,
  /// give up).
  static String? _parseSylt(Uint8List b) {
    try {
      if (b.length < 7) return null;
      final enc = b[0];
      final timeFormat = b[4];
      if (timeFormat != 2) return null; // Frame count format cannot be converted
      final wide = enc == 1 || enc == 2;
      int pos = 6;
      // descriptor
      if (wide) {
        while (pos + 1 < b.length && !(b[pos] == 0 && b[pos + 1] == 0)) {
          pos += 2;
        }
        pos += 2;
      } else {
        while (pos < b.length && b[pos] != 0) {
          pos++;
        }
        pos += 1;
      }

      final rows = <(int, String)>[];
      while (pos < b.length) {
        final (text, next) = _readNullString(b, pos, wide);
        if (next + 4 > b.length) break;
        final stamp = _be32(b, next);
        pos = next + 4;
        if (text.trim().isEmpty && rows.isNotEmpty) continue;
        rows.add((stamp, text));
      }
      if (rows.isEmpty) return null;
      rows.sort((a, b2) => a.$1.compareTo(b2.$1));
      final sb = StringBuffer();
      for (final (ms, text) in rows) {
        sb.writeln('[${_msToLrcStamp(ms)}]$text');
      }
      return sb.toString();
    } catch (_) {
      return null;
    }
  }

  // ════════════════════════ Vorbis Comment（FLAC / OGG）════════════════════════

  static List<String>? _readFlac(RandomAccessFile raf,
      {int start = 0, Map<String, String>? tags}) {
    try {
      int pos = start + 4; // Skip fLaC
      while (true) {
        final head = _readAt(raf, pos, 4);
        if (head.length < 4) return null;
        final isLast = (head[0] & 0x80) != 0;
        final type = head[0] & 0x7F;
        final size = (head[1] << 16) | (head[2] << 8) | head[3];
        if (type == 4) {
          final block = _readAt(raf, pos + 4, size);
          if (block.length < size) return null;
          return _parseVorbisComments(block, start: 0, tags: tags);
        }
        if (isLast || size < 0 || size > (16 << 20)) return null;
        pos += 4 + size;
      }
    } catch (_) {
      return null;
    }
  }

  static List<String>? _readOgg(RandomAccessFile raf,
      {int start = 0, Map<String, String>? tags}) {
    try {
      final scan = _readAt(raf, start, _maxOggScanBytes);
      // Vorbis: 0x03 'vorbis'；Opus: 'OpusTags'
      int commentStart = -1;
      for (int i = 0; i + 7 <= scan.length; i++) {
        if (scan[i] == 0x03 &&
            _equalsAscii(scan, i + 1, 'vorbis')) {
          commentStart = i + 7;
          break;
        }
        if (_equalsAscii(scan, i, 'OpusTags')) {
          commentStart = i + 8;
          break;
        }
      }
      if (commentStart < 0) return null;
      return _parseVorbisComments(scan, start: commentStart, tags: tags);
    } catch (_) {
      return null;
    }
  }

  /// Parse the Vorbis Comment structure: supplier length (4LE) + supplier + number of entries (4LE)
  /// + N items [length (4LE) + "KEY=value"]. [start] is the starting offset, which can scan
  /// backward by up to 2MB. When [tags] is passed in, TITLE / ARTIST / ALBUMARTIST are collected at
  /// the same time (the first one takes effect; ALBUMARTIST has a separate albumartist slot to
  /// avoid knocking it out when it appears before ARTIST).
  static List<String>? _parseVorbisComments(Uint8List b,
      {required int start, Map<String, String>? tags}) {
    try {
      int pos = start;
      int readLe32() {
        if (pos + 4 > b.length) throw RangeError('vorbis eof');
        final v = b[pos] | (b[pos + 1] << 8) | (b[pos + 2] << 16) | (b[pos + 3] << 24);
        pos += 4;
        return v;
      }

      final vendorLen = readLe32();
      if (vendorLen < 0 || vendorLen > (1 << 20)) return null;
      pos += vendorLen;
      final count = readLe32();
      if (count < 0 || count > 512) return null;

      final texts = <String>[];
      for (int i = 0; i < count; i++) {
        final len = readLe32();
        if (len < 0 || pos + len > b.length || len > (1 << 20)) break;
        final entry = utf8.decode(b.sublist(pos, pos + len), allowMalformed: true);
        pos += len;
        final eq = entry.indexOf('=');
        if (eq <= 0) continue;
        final key = entry.substring(0, eq).toUpperCase().replaceAll(RegExp(r'\s+'), '');
        final value = entry.substring(eq + 1);
        // contains('LYRICS') is compatible with key variants: lyrics / LYRICS:eng / UNSYNCEDLYRICS etc.
        if (key.contains('LYRICS')) {
          texts.add(value);
        } else if (tags != null) {
          if (key == 'TITLE') {
            tags.putIfAbsent('title', () => value);
          } else if (key == 'ARTIST') {
            tags.putIfAbsent('artist', () => value);
          } else if (key == 'ALBUMARTIST') {
            tags.putIfAbsent('albumartist', () => value);
          }
        }
      }
      return texts.isEmpty ? null : texts;
    } catch (_) {
      return null;
    }
  }

  // ════════════════════════ MP4 / M4A ════════════════════════

  static List<String>? _readMp4(RandomAccessFile raf, {int start = 0}) {
    try {
      final length = raf.lengthSync();
      final ilst = _findMp4Ilst(raf, start, length);
      if (ilst < 0) return null;
      final text = _readMp4IlstText(raf, ilst, length, '\u00A9lyr');
      return text == null ? null : [text];
    } catch (_) {
      return null;
    }
  }

  /// Read MP4 base tags: ©nam (title) and ©ART (artist) within ilst.
  static void _readMp4Tags(RandomAccessFile raf,
      {int start = 0, required Map<String, String> tags}) {
    try {
      final length = raf.lengthSync();
      final ilst = _findMp4Ilst(raf, start, length);
      if (ilst < 0) return;
      final title = _readMp4IlstText(raf, ilst, length, '\u00A9nam');
      if (title != null) tags.putIfAbsent('title', () => title);
      final artist = _readMp4IlstText(raf, ilst, length, '\u00A9ART');
      if (artist != null) tags.putIfAbsent('artist', () => artist);
    } catch (_) {
      // Silent: Tag reading failure does not affect the main process
    }
  }

  /// Drill down layer by layer moov → udta → meta → ilst, and return the starting offset of the
  /// ilst atomic content area.
  static int _findMp4Ilst(RandomAccessFile raf, int start, int fileLength) {
    int pos = start;
    for (final name in ['moov', 'udta', 'meta', 'ilst']) {
      final found = _findMp4Atom(raf, pos, fileLength, name);
      if (found < 0) return -1;
      // There are 4 bytes version/flags after the meta atom header, and the sub-atoms start from +8+4
      pos = (name == 'meta') ? found + 12 : found + 8;
    }
    return pos;
  }

  /// Read the UTF-8 text in the data atom in the atom named [name] in ilst.
  static String? _readMp4IlstText(
      RandomAccessFile raf, int ilstStart, int fileLength, String name) {
    final target = _findMp4Atom(raf, ilstStart, fileLength, name);
    if (target < 0) return null;

    // data atom within the atom: size + 'data' + version/flags(4) + reserved(4) + utf8 text
    final head = _readAt(raf, target, 8);
    if (head.length < 8) return null;
    final size = _be32(head, 0);
    if (size <= 16 || size > (4 << 20)) return null;
    final dataHead = _readAt(raf, target + 8, 16);
    if (dataHead.length < 16 || !_equalsAscii(dataHead, 4, 'data')) return null;
    final textBytes = _readAt(raf, target + 24, size - 16);
    final text = utf8.decode(textBytes, allowMalformed: true);
    return text.trim().isEmpty ? null : text;
  }

  /// Scan atoms in the same layer one by one within the range [start, end) and return the atom head
  /// offset named [name].
  static int _findMp4Atom(RandomAccessFile raf, int start, int end, String name) {
    try {
      int pos = start;
      while (pos + 8 <= end) {
        final head = _readAt(raf, pos, 8);
        if (head.length < 8) return -1;
        var size = _be32(head, 0);
        final type = String.fromCharCodes(head.sublist(4, 8));
        if (size == 1) {
          // 64-bit length: Reading high 4 bytes is enough (if the audio file is much smaller than 4GB, the first two layers will be processed in 64-bit)
          final ext = _readAt(raf, pos + 8, 8);
          if (ext.length < 8) return -1;
          final hi = _be32(ext, 0);
          final lo = _be32(ext, 4);
          size = hi == 0 ? lo : end; // For extreme cases exceeding 4GB, scan directly to the end.
        } else if (size == 0) {
          size = end - pos;
        }
        if (size < 8) return -1;
        if (type == name) return pos;
        pos += size;
      }
      return -1;
    } catch (_) {
      return -1;
    }
  }

  // ════════════════════════ APEv2 ════════════════════════

  static List<String>? _readApeV2(RandomAccessFile raf, int fileLength,
      [Map<String, String>? tags]) {
    try {
      // The last 32 bytes are footer: magic(8) + version(4) + size(4) + items(4) + flags(4) + reserved(8)
      final footStart = fileLength - 32;
      if (footStart < 32) return null;
      final foot = _readAt(raf, footStart, 32);
      if (foot.length < 32 || !_equalsAscii(foot, 0, 'APETAGEX')) return null;

      final tagSize = _le32(foot, 12); // Contains footer (add 32 if header is included)
      final itemCount = _le32(foot, 16);
      final flags = _le32(foot, 20);
      if (tagSize <= 32 || tagSize > (8 << 20) || itemCount <= 0 || itemCount > 1000) {
        return null;
      }
      final hasHeader = (flags & 0x20000000) != 0; // bit29: tag contains header
      final itemsStart = footStart - (tagSize - 32) - (hasHeader ? 32 : 0);
      if (itemsStart < 0) return null;

      final items = _readAt(raf, itemsStart, tagSize - 32);
      int pos = 0;
      for (int i = 0; i < itemCount && pos + 8 <= items.length; i++) {
        final valueSize = _le32(items, pos);
        final valueFlags = _le32(items, pos + 4);
        pos += 8;
        int keyEnd = pos;
        while (keyEnd < items.length && items[keyEnd] != 0) {
          keyEnd++;
        }
        if (keyEnd >= items.length) break;
        final key = String.fromCharCodes(items.sublist(pos, keyEnd));
        pos = keyEnd + 1;
        if (pos + valueSize > items.length) break;
        if (valueSize <= (4 << 20) && (valueFlags & 0x6) == 0) {
          // type 0 = UTF-8 text
          final text =
              utf8.decode(items.sublist(pos, pos + valueSize), allowMalformed: true);
          final ku = key.toUpperCase();
          if (ku == 'LYRICS') {
            if (text.trim().isNotEmpty) return [text];
          } else if (tags != null) {
            if (ku == 'ARTIST') {
              tags.putIfAbsent('artist', () => text);
            } else if (ku == 'ALBUM ARTIST') {
              tags.putIfAbsent('albumartist', () => text);
            } else if (ku == 'TITLE') {
              tags.putIfAbsent('title', () => text);
            }
          }
        }
        pos += valueSize;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  // ════════════════════════ WAV ════════════════════════

  /// WAV's ID3 is usually in the 'id3' chunk, but the location is uncertain; directly scan the
  /// front section of the RIFF area to find the 'ID3' magic number. Also collects the underlying
  /// text frame when passing in [tags].
  static List<String>? _readWavId3(RandomAccessFile raf,
      [Map<String, String>? tags]) {
    try {
      final scan = _readAt(raf, 0, _maxWavScanBytes);
      for (int i = 12; i + 10 <= scan.length; i++) {
        if (scan[i] == 0x49 && scan[i + 1] == 0x44 && scan[i + 2] == 0x33) {
          // Found 'ID3'; rough legal check: version byte < 5
          if (scan[i + 3] <= 4) {
            final texts = _readId3v2(raf, offset: i, tags: tags);
            if (texts != null) return texts;
          }
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// The total length of the file header ID3v2 tag (including the 10-byte header and possible
  /// footer); returns 0 if there is no ID3.
  static int _id3TagEnd(RandomAccessFile raf) {
    try {
      final header = _readAt(raf, 0, 10);
      if (header.length < 10 || !_equalsAscii(header, 0, 'ID3')) return 0;
      int size = 10 + _synchsafe(header, 6);
      if ((header[5] & 0x10) != 0) size += 10; // footer
      return size;
    } catch (_) {
      return 0;
    }
  }

  // ════════════════════════ Utility functions ════════════════════════

  static bool _hasLrcTimestamps(String text) {
    // Synchronous lyrics are considered to be synchronized lyrics only if at least two timestamps appear at the beginning of the line, to avoid misjudgment of ordinary text starting with "["
    final re = RegExp(r'\[\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?\]');
    if (re.allMatches(text).length >= 2) return true;
    // Milliseconds verbatim format (KRC plain text variant): [start ms, line duration ms]
    final ms = RegExp(r'\[\d{1,7},\d{1,7}\]');
    return ms.allMatches(text).length >= 2;
  }

  static String _msToLrcStamp(int ms) {
    final m = ms ~/ 60000;
    final s = (ms % 60000) ~/ 1000;
    final frac = ms % 1000;
    return '${m.toString().padLeft(2, '0')}:'
        '${s.toString().padLeft(2, '0')}.'
        '${frac.toString().padLeft(3, '0')}';
  }

  /// Reads a null-terminated string of encoding width, returning (text, offset after termination).
  static (String, int) _readNullString(Uint8List b, int start, bool wide) {
    if (wide) {
      int i = start;
      while (i + 1 < b.length && !(b[i] == 0 && b[i + 1] == 0)) {
        i += 2;
      }
      return (_decodeUtf16(b.sublist(start, i)), i + 2);
    }
    int i = start;
    while (i < b.length && b[i] != 0) {
      i++;
    }
    return (latin1.decode(b.sublist(start, i)), i + 1);
  }

  static String? _decodeText(Uint8List bytes, int enc) {
    try {
      switch (enc) {
        case 0:
          return latin1.decode(bytes);
        case 1:
          return _decodeUtf16(bytes);
        case 2:
          return _decodeUtf16(bytes, bigEndian: true);
        case 3:
        default:
          return utf8.decode(bytes, allowMalformed: true);
      }
    } catch (_) {
      return null;
    }
  }

  /// UTF-16 decoding (dart:convert has no built-in): press BOM or specify endianness.
  static String _decodeUtf16(Uint8List bytes, {bool bigEndian = false}) {
    if (bytes.length < 2) return '';
    bool be = bigEndian;
    int start = 0;
    if (bytes[0] == 0xFF && bytes[1] == 0xFE) {
      be = false;
      start = 2;
    } else if (bytes[0] == 0xFE && bytes[1] == 0xFF) {
      be = true;
      start = 2;
    }
    final units = <int>[];
    for (int i = start; i + 1 < bytes.length; i += 2) {
      units.add(be ? (bytes[i] << 8) | bytes[i + 1] : bytes[i] | (bytes[i + 1] << 8));
    }
    return String.fromCharCodes(units);
  }

  /// Anti-synchronization: FF 00 → FF.
  static Uint8List _deUnsync(Uint8List b) {
    final out = BytesBuilder(copy: false);
    int i = 0;
    while (i < b.length) {
      if (i + 1 < b.length && b[i] == 0xFF && b[i + 1] == 0x00) {
        out.addByte(0xFF);
        i += 2;
      } else {
        out.addByte(b[i]);
        i++;
      }
    }
    return out.toBytes();
  }

  /// Positioned read: Set the file position to [start] and then read [count] bytes (maybe less than
  /// count).
  static Uint8List _readAt(RandomAccessFile raf, int start, int count) {
    raf.setPositionSync(start);
    return raf.readSync(count);
  }

  static bool _isPrintableId(String id) {
    for (final c in id.codeUnits) {
      if (!((c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A))) return false;
    }
    return true;
  }

  static bool _isMp3FrameSync(Uint8List head) {
    return head.length >= 2 && head[0] == 0xFF && (head[1] & 0xE0) == 0xE0;
  }

  static int _synchsafe(Uint8List b, int off) =>
      (b[off] & 0x7F) << 21 | (b[off + 1] & 0x7F) << 14 | (b[off + 2] & 0x7F) << 7 | (b[off + 3] & 0x7F);

  static int _be32(Uint8List b, int off) =>
      (b[off] << 24) | (b[off + 1] << 16) | (b[off + 2] << 8) | b[off + 3];

  static int _le32(Uint8List b, int off) =>
      b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24);

  static bool _equalsAscii(Uint8List b, int off, String s) {
    if (off + s.length > b.length) return false;
    for (int i = 0; i < s.length; i++) {
      if (b[off + i] != s.codeUnitAt(i)) return false;
    }
    return true;
  }

  static bool _equalsAt(Uint8List b, int off, String s) => _equalsAscii(b, off, s);

  static bool _startsWith(Uint8List b, List<int> magic) {
    if (b.length < magic.length) return false;
    for (int i = 0; i < magic.length; i++) {
      if (b[i] != magic[i]) return false;
    }
    return true;
  }
}
