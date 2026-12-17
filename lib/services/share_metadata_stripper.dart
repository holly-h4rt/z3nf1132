import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'image_metadata_service.dart';

/// The metadata stripping entrance of "Safe Sharing" - the **sole source** for capability
/// determination and stripping implementation.
///
/// The same criterion [isSupported] is used for both UI (whether the three-point menu should show
/// "Safe Sharing") and execution (really peeling it off) to avoid multi-entry inconsistencies such
/// as "there are options in the menu, but nothing happens when you click on it".
///
/// For both types of strategies, security ranks first:
/// * **Image (JPEG/PNG) **: Delete the entire EXIF/GPS/ICC block according to the segmented structure. JPEG/PNG by
/// "Segments with length" are strung together, and the file is still legal after deleting the segment (it does not rely on any absolute offset).
/// * **Document (ZIP/PDF)**: **Equal-length in-place coverage** - only clear the timestamp and replace the string content with
/// Spaces, all length fields and offsets are not moved by one byte, so there is no risk of "not being able to open after clearing".
/// The price is that when a cleanable location cannot be found, it must honestly give up (return null), and the caller will degenerate into ordinary sharing.
class ShareMetadataStripper {
  const ShareMetadataStripper._();

  /// The upper limit of the volume that can be read into memory at one time and covered with equal
  /// lengths.
  ///
  /// It is better not to give a "Safe Sharing" option if it exceeds this value - giving an option
  /// that will burst the phone (OOM) is worse than no option at all. The image is naturally much
  /// smaller than this value; when the compressed package/PDF exceeds this size, it is not suitable
  /// for IM sharing.
  static const int maxBytes = 96 * 1024 * 1024;

  /// Whether the path can safely strip metadata (also used to determine whether the menu displays
  /// "Safe Sharing").
  static bool isSupported(String path) {
    final ext = _ext(path);
    const strippable = {'.jpg', '.jpeg', '.png', '.zip', '.pdf'};
    if (!strippable.contains(ext)) return false;
    try {
      final file = File(path);
      if (!file.existsSync()) return false;
      return file.lengthSync() <= maxBytes;
    } catch (_) {
      return false;
    }
  }

  /// Strip metadata and return new bytes; null = this file cannot be safely stripped (the caller
  /// degrades to a normal share).
  static Uint8List? strip(Uint8List src, String path) {
    switch (_ext(path)) {
      case '.jpg':
      case '.jpeg':
        return ImageMetadataService.stripMetadataBytes(src);
      case '.png':
        return ImageMetadataService.stripMetadataBytes(src, isPng: true);
      case '.zip':
        return _stripZip(src);
      case '.pdf':
        return _stripPdf(src);
    }
    return null;
  }

  static String _ext(String path) => p.extension(path).toLowerCase();

  // ─── ZIP: Clean in place for equal length ──────────────────────────────────────────────
  //
  // ZIP Everything that will be leaked is placed in the "fixed-length header field", so it can be accurately covered:
  // 1. Modification time/date of each entry (one copy is stored in the local file header and in the central directory)
  // 2. Archive comments and comments for each entry (plain text, many tools will write the packaging path)
  // 3. The real timestamp saved in the extended field (UT 0x5455 / NTFS 0x000a)
  // The **name** of the entry is also private (possibly with a username), but changing it will affect all offsets and
  // The central directory can only be repackaged - the cost and risk are too high, so it is not done.

  static const int _sigLocal = 0x04034b50;
  static const int _sigCentral = 0x02014b50;
  static const int _sigEocd = 0x06054b50;

  static Uint8List? _stripZip(Uint8List src) {
    final n = src.length;
    if (n < 22) return null;
    final eocd = _findEocd(src);
    if (eocd < 0) return null;
    // Zip64 (>4GB or >65535 entries) offsets in Zip64 EOCD are not handled by this implementation ⇒
    // Give up honestly and leave it to ordinary people to share.
    final cdSize = _u32(src, eocd + 12);
    final cdOffset = _u32(src, eocd + 16);
    if (cdOffset == 0xFFFFFFFF || cdSize == 0xFFFFFFFF) return null;
    if (cdOffset < 0 || cdOffset >= n) return null;

    final out = Uint8List.fromList(src);

    // Archive comments: fill in the blanks directly (the length remains unchanged ⇒ EOCD itself does not need to be modified)
    final commentLen = _u32(src, eocd + 20) & 0xFFFF;
    if (commentLen > 0 && eocd + 22 + commentLen <= n) {
      _fill(out, eocd + 22, commentLen, _space);
    }

    var entries = 0;
    var off = cdOffset;
    while (off + 46 <= n && _u32(src, off) == _sigCentral) {
      _zeroDosTime(out, off + 12);
      final nameLen = _u16(src, off + 28);
      final extraLen = _u16(src, off + 30);
      final cmtLen = _u16(src, off + 32);
      final localOffset = _u32(src, off + 42);
      entries++;

      final extraAt = off + 46 + nameLen;
      if (extraAt + extraLen + cmtLen > n) break;
      _zeroZipExtraTimestamps(out, extraAt, extraLen);
      _fill(out, extraAt + extraLen, cmtLen, _space);

      // There is another copy of the same timestamp in the local file header.
      if (localOffset + 30 <= n && _u32(src, localOffset) == _sigLocal) {
        _zeroDosTime(out, localOffset + 10);
        final lNameLen = _u16(src, localOffset + 26);
        final lExtraLen = _u16(src, localOffset + 28);
        _zeroZipExtraTimestamps(out, localOffset + 30 + lNameLen, lExtraLen);
      }

      off = extraAt + extraLen + cmtLen;
    }

    return entries == 0 ? null : out;
  }

  /// Search EOCD from the end forward (the maximum archive comment length is 64KB, so the maximum
  /// lookback time is 65557 bytes).
  static int _findEocd(Uint8List b) {
    final lowest = b.length - 65557 > 0 ? b.length - 65557 : 0;
    for (var i = b.length - 22; i >= lowest; i--) {
      if (_u32(b, i) == _sigEocd) return i;
    }
    return -1;
  }

  /// DOS All 0s in the date field are illegal values (will be displayed as year 0), so write
  /// 1980-01-01 00:00:00.
  static void _zeroDosTime(Uint8List b, int at) {
    if (at + 4 > b.length) return;
    b[at] = 0;
    b[at + 1] = 0;
    b[at + 2] = 0x21;
    b[at + 3] = 0x00;
  }

  /// The extended field itself cannot be moved (changes in length will affect all offsets), but the
  /// **timestamp value** saved in it can be cleared in place: the field header and length remain
  /// the same, but the time changes to 0.
  static void _zeroZipExtraTimestamps(Uint8List b, int at, int len) {
    final end = at + len > b.length ? b.length : at + len;
    var i = at;
    while (i + 4 <= end) {
      final id = _u16(b, i);
      final size = _u16(b, i + 2);
      if (size == 0 || i + 4 + size > end) return;
      final body = i + 4;
      if (id == 0x5455) {
        // UT: flags(1B) + modification/access/creation time (4B each, depending on the flags bit to determine whether it exists)
        final flags = b[body];
        var q = body + 1;
        for (var k = 0; k < 3; k++) {
          if (flags & (1 << k) == 0) continue;
          if (q + 4 > body + size) break;
          _fill(b, q, 4, 0);
          q += 4;
        }
      } else if (id == 0x000A) {
        // NTFS: Reserve 4B + several (tag 2B, length 2B, value); tag 1 = three FILETIME
        var q = body + 4;
        while (q + 4 <= body + size) {
          final tag = _u16(b, q);
          final tlen = _u16(b, q + 2);
          if (q + 4 + tlen > body + size) break;
          if (tag == 1 && tlen >= 24) _fill(b, q + 4, 24, 0);
          q += 4 + tlen;
        }
      }
      i = body + size;
    }
  }

  // ─── PDF: Clean in place for equal length ──────────────────────────────────────────────
  //
  // Do not do PDF parsing (you must correctly handle xref streams, incremental updates, and object streams before you dare to rewrite, and the wrong writing is the file
  // damaged), instead overwrite the **plaintext metadata** in the original bytes: replace the string content with spaces,
  // Hexadecimal transposition of '0' (i.e. all zero bytes). The length remains unchanged in one byte ⇒ xref table and all offsets
  // Still all correct.
  //
  // Limitations (I would rather give up than take risks): Encryption PDF (the string is ciphertext and cannot be found), /Info is pressed
  // PDF of the object stream (cannot be found in the compressed data) ⇒ Returns null, degenerating into ordinary sharing.

  static const List<String> _pdfInfoKeys = [
    '/Title',
    '/Author',
    '/Subject',
    '/Keywords',
    '/Creator',
    '/Producer',
    '/CreationDate',
    '/ModDate',
    '/Trapped',
    '/Company',
    '/SourceModified',
  ];

  static Uint8List? _stripPdf(Uint8List src) {
    if (!_matchesAscii(src, 0, '%PDF-')) return null;
    // Encryption PDF: The main text is all ciphertext, and it is meaningless to cover it in place (it should not claim that "metadata has been removed")
    if (_indexOfBytes(src, _ascii('/Encrypt'), 0) >= 0) return null;

    final out = Uint8List.fromList(src);
    var changed = 0;
    for (final key in _pdfInfoKeys) {
      changed += _blankPdfTextStrings(out, _ascii(key));
    }
    changed += _blankXmpPackets(out);
    return changed == 0 ? null : out;
  }

  /// Replace the **content** of `/Key (...)` / `/Key <...>` with spaces / '0' in place. After
  /// covering the entire content (including escape sequences), the brackets are naturally balanced,
  /// and the result is always a legal empty string.
  static int _blankPdfTextStrings(Uint8List b, List<int> key) {
    var hits = 0;
    var from = 0;
    var i = _indexOfBytes(b, key, from);
    while (i >= 0) {
      from = i + key.length;
      // Must be an independent name token: the previous byte is the delimiter or the beginning of the file
      if (i > 0 && !_isPdfDelimiter(b[i - 1])) {
        i = _indexOfBytes(b, key, from);
        continue;
      }
      var q = i + key.length;
      while (q < b.length && _isPdfSpace(b[q])) {
        q++;
      }
      if (q < b.length && b[q] == _lparen) {
        final close = _pdfLiteralStringEnd(b, q);
        if (close > q) {
          _fill(b, q + 1, close - q - 1, _space);
          hits++;
          from = close;
        }
      } else if (q < b.length && b[q] == _lt) {
        final close = _indexOfByte(b, _gt, q + 1);
        if (close > q) {
          _fill(b, q + 1, close - q - 1, 0x30);
          hits++;
          from = close + 1;
        }
      }
      i = _indexOfBytes(b, key, from);
    }
    return hits;
  }

  /// Returns the subscript of `)` paired with `(`; handles `\` escaping and nested brackets.
  static int _pdfLiteralStringEnd(Uint8List b, int open) {
    var depth = 1;
    var i = open + 1;
    while (i < b.length) {
      final c = b[i];
      if (c == 0x5C) {
        i += 2;
        continue;
      }
      if (c == _lparen) {
        depth++;
      } else if (c == _rparen) {
        depth--;
        if (depth == 0) return i;
      }
      i++;
    }
    return -1;
  }

  /// XMP Metadata packets (`<?xpacket begin=...` to `<?xpacket end=...?>`) are replaced with
  /// spaces. The XMP specification itself allows padding with blanks at the end of the package for
  /// in-place editing, so "blanking the entire paragraph" is harmless to the PDF structure, but the
  /// properties of camera/author/GPS/edit history no longer exist.
  static int _blankXmpPackets(Uint8List b) {
    final begin = _ascii('<?xpacket begin=');
    final end = _ascii('<?xpacket end=');
    var hits = 0;
    var from = 0;
    var i = _indexOfBytes(b, begin, from);
    while (i >= 0) {
      final endAt = _indexOfBytes(b, end, i);
      if (endAt < 0) break;
      final gt = _indexOfByte(b, _gt, endAt);
      if (gt < 0) break;
      _fill(b, i, gt + 1 - i, _space);
      hits++;
      from = gt + 1;
      i = _indexOfBytes(b, begin, from);
    }
    return hits;
  }

  // ─── Byte tools ──────────────────────────────────────────────────────

  static const int _space = 0x20;
  static const int _lparen = 0x28;
  static const int _rparen = 0x29;
  static const int _lt = 0x3C;
  static const int _gt = 0x3E;

  static int _u16(Uint8List b, int at) {
    if (at + 2 > b.length) return 0;
    return b[at] | (b[at + 1] << 8);
  }

  static int _u32(Uint8List b, int at) {
    if (at + 4 > b.length) return 0;
    return b[at] |
        (b[at + 1] << 8) |
        (b[at + 2] << 16) |
        (b[at + 3] << 24);
  }

  static void _fill(Uint8List b, int at, int len, int value) {
    final end = at + len > b.length ? b.length : at + len;
    for (var i = at < 0 ? 0 : at; i < end; i++) {
      b[i] = value;
    }
  }

  static int _indexOfByte(Uint8List b, int value, int from) {
    for (var i = from < 0 ? 0 : from; i < b.length; i++) {
      if (b[i] == value) return i;
    }
    return -1;
  }

  static int _indexOfBytes(Uint8List b, List<int> needle, int from) {
    if (needle.isEmpty) return -1;
    final last = b.length - needle.length;
    for (var i = from < 0 ? 0 : from; i <= last; i++) {
      var matched = true;
      for (var j = 0; j < needle.length; j++) {
        if (b[i + j] != needle[j]) {
          matched = false;
          break;
        }
      }
      if (matched) return i;
    }
    return -1;
  }

  static bool _matchesAscii(Uint8List b, int at, String text) {
    if (at + text.length > b.length) return false;
    for (var i = 0; i < text.length; i++) {
      if (b[at + i] != text.codeUnitAt(i)) return false;
    }
    return true;
  }

  static List<int> _ascii(String s) => s.codeUnits;

  /// PDF Blank characters: NUL / HT / LF / FF / CR / SP (**not included** VT=0x0B).
  static bool _isPdfSpace(int c) =>
      c == 0x00 || c == 0x20 || (c >= 0x09 && c <= 0x0D && c != 0x0B);

  /// PDF delimiter (legal boundary of name token).
  static bool _isPdfDelimiter(int c) {
    const delimiters = [
      0x28, 0x29, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x25,
    ];
    return delimiters.contains(c) || _isPdfSpace(c);
  }
}
