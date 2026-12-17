import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/services/share_metadata_stripper.dart';

/// Regression testing: "Safe Sharing" must **really** remove metadata, and **never** modify files.
///
/// Why is it so serious: Safe sharing is a promise that "users think their privacy has been cleared and then send it out."
/// Faking success (saying that it has been cleaned but not cleaning it yet) is worse than not doing it; and cleaning the file (cannot be opened) is also an accident.
/// Therefore, three types of assertions are pinned here:
/// 1. Everything that needs to be cleared has been cleared (picture walking has been implemented; ZIP’s timestamp/comments/extended fields; PDF’s /Info + XMP);
/// 2. The file structure does not change one byte - the length remains unchanged, the bracket balance remains unchanged, and the entry content remains unchanged;
/// 3. There is no guarantee that impersonation will not succeed during cleanup (encryption PDF / Zip64 returns null, and the caller will downgrade to normal sharing).
void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('zf_share_strip_');
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  // ───Tools──────────────────────────────────────────────────────────

  int u16(Uint8List b, int at) => b[at] | (b[at + 1] << 8);

  /// Find a substring in the byte stream (returns -1 if not found).
  int find(Uint8List hay, List<int> needle) {
    for (var i = 0; i + needle.length <= hay.length; i++) {
      var ok = true;
      for (var j = 0; j < needle.length; j++) {
        if (hay[i + j] != needle[j]) {
          ok = false;
          break;
        }
      }
      if (ok) return i;
    }
    return -1;
  }

  /// Manually create a minimum ZIP (single entry, stored, no data descriptor). The archive package
  /// "with real timestamps in the extended fields" cannot be generated using the archive package,
  /// so it can only be assembled manually.
  Uint8List buildZip({
    String name = 'a.txt',
    String data = 'hello world',
    int modTime = 0x8888,
    int modDate = 0x5C41,
    List<int> extra = const [],
    String entryComment = 'entry comment',
    String archiveComment = 'archive comment',
  }) {
    final nameBytes = utf8.encode(name);
    final dataBytes = utf8.encode(data);
    final cmtBytes = utf8.encode(entryComment);
    final acBytes = utf8.encode(archiveComment);
    final out = BytesBuilder();

    void w16(int v) {
      out.addByte(v & 0xFF);
      out.addByte((v >> 8) & 0xFF);
    }

    void w32(int v) {
      out.addByte(v & 0xFF);
      out.addByte((v >> 8) & 0xFF);
      out.addByte((v >> 16) & 0xFF);
      out.addByte((v >> 24) & 0xFF);
    }

    // Local file header + data
    w32(0x04034B50);
    w16(20);
    w16(0);
    w16(0);
    w16(modTime);
    w16(modDate);
    w32(0);
    w32(dataBytes.length);
    w32(dataBytes.length);
    w16(nameBytes.length);
    w16(extra.length);
    out.add(nameBytes);
    out.add(extra);
    out.add(dataBytes);

    // central directory
    final cdStart = out.length;
    w32(0x02014B50);
    w16(20);
    w16(20);
    w16(0);
    w16(0);
    w16(modTime);
    w16(modDate);
    w32(0);
    w32(dataBytes.length);
    w32(dataBytes.length);
    w16(nameBytes.length);
    w16(extra.length);
    w16(cmtBytes.length);
    w16(0);
    w16(0);
    w32(0);
    w32(0);
    out.add(nameBytes);
    out.add(extra);
    out.add(cmtBytes);
    final cdSize = out.length - cdStart;

    // EOCD
    w32(0x06054B50);
    w16(0);
    w16(0);
    w16(1);
    w16(1);
    w32(cdSize);
    w32(cdStart);
    w16(acBytes.length);
    out.add(acBytes);

    return out.toBytes();
  }

  // ─── Ability judgment ─────────────────────────────────────────────────────

  test('Capability judgment: Only give the "Safe Sharing" option to formats that can guarantee stripping', () {
    final jpg = File(p.join(tmp.path, 'a.jpg'))..writeAsBytesSync([0xFF, 0xD8]);
    final zip = File(p.join(tmp.path, 'a.zip'))..writeAsBytesSync([1, 2, 3]);
    final pdf = File(p.join(tmp.path, 'a.pdf'))..writeAsBytesSync([1, 2, 3]);
    final txt = File(p.join(tmp.path, 'a.txt'))..writeAsBytesSync([1, 2, 3]);
    final gif = File(p.join(tmp.path, 'a.gif'))..writeAsBytesSync([1, 2, 3]);

    expect(ShareMetadataStripper.isSupported(jpg.path), isTrue);
    expect(ShareMetadataStripper.isSupported(zip.path), isTrue);
    expect(ShareMetadataStripper.isSupported(pdf.path), isTrue);
    expect(ShareMetadataStripper.isSupported(txt.path), isFalse,
        reason: 'Plain text has no metadata that can be stripped away, and giving options is a lie.');
    expect(ShareMetadataStripper.isSupported(gif.path), isFalse,
        reason: 'GIF/WebP etc. cannot be guaranteed to be removed and are consistent with the criteria in the image viewer.');
    expect(ShareMetadataStripper.isSupported(p.join(tmp.path, 'nope.zip')),
        isFalse,
        reason: 'Cannot give option when file does not exist');
  });

  test('Volume upper limit: No option will be given to files that exceed the upper limit (I would rather not give it than give an option with OOM)', () {
    final big = File(p.join(tmp.path, 'big.zip'));
    // truncate directly extends the length to the upper limit without actually writing 96MB of data.
    final raf = big.openSync(mode: FileMode.write);
    raf.truncateSync(ShareMetadataStripper.maxBytes + 1);
    raf.closeSync();
    expect(ShareMetadataStripper.isSupported(big.path), isFalse);
    expect(ShareMetadataStripper.strip(
            Uint8List.fromList([1, 2, 3]), big.path), isNull);
  });

  // ─── ZIP ────────────────────────────────────────────────────────────────

  test('ZIP: The true timestamp in the extended field (UT / NTFS) is also cleared, and the field length remains unchanged.', () {
    final ut = <int>[
      0x55, 0x54, 0x05, 0x00, // id=0x5455(UT) size=5
      0x01, // flags: only mtime
      0x11, 0x22, 0x33, 0x44, // mtime = 0x44332211
    ];
    final ntfs = <int>[
      0x0A, 0x00, 0x20, 0x00, // id=0x000a(NTFS) size=32
      0, 0, 0, 0, // Reserved bit
      0x01, 0x00, 0x18, 0x00, // tag=1, 24 bytes FILETIME
      ...List<int>.filled(24, 0xAB),
    ];
    final extra = [...ut, ...ntfs];
    final src = buildZip(extra: extra);

    final out = ShareMetadataStripper.strip(src, 'x.zip')!;

    expect(out.length, src.length, reason: 'Equal-length coverage: not a single byte is allowed to become longer or shorter.');
    // The time value of UT is cleared, but id/size/flags is left intact
    expect(find(out, [0x55, 0x54, 0x05, 0x00, 0x01, 0, 0, 0, 0]) >= 0, isTrue,
        reason: 'The mtime of the UT extension field is not cleared.');
    expect(find(out, [0x11, 0x22, 0x33, 0x44]) >= 0, isFalse,
        reason: 'The real timestamp is still in the file, which means it has not been cleared.');
    // The three FILETIME of NTFS are cleared and the field header remains unchanged.
    expect(
        find(out, [
          0x0A, 0x00, 0x20, 0x00, 0, 0, 0, 0, 0x01, 0x00, 0x18, 0x00,
          ...List<int>.filled(24, 0),
        ]) >=
            0,
        isTrue,
        reason: 'NTFS extension field FILETIME is not cleared');
    expect(out.where((b) => b == 0xAB).isEmpty, isTrue,
        reason: 'The original content of FILETIME is still there');
  });

  test('ZIP: The entry/archive comments are replaced by spaces, the timestamp is cleared, and the length and entry content remain unchanged.', () {
    final src = buildZip(
      entryComment: 'C:\\Users\\jane\\secret',
      archiveComment: 'packed by jane',
    );

    final out = ShareMetadataStripper.strip(src, 'x.zip')!;
    expect(out.length, src.length);

    // ASCII Comment content must completely disappear
    final asLatin = latin1.decode(out);
    expect(asLatin.contains('jane'), isFalse,
        reason: 'The path/username in the comment must be cleared');
    expect(asLatin.contains('packed by'), isFalse);

    // Entry data remains as is (stored, directly comparable)
    expect(find(out, utf8.encode('hello world')) >= 0, isTrue,
        reason: 'Strip metadata and do not allow content to be modified');

    // Both DOS times/dates are reset to 1980-01-01 00:00:00
    final local = find(out, [0x50, 0x4B, 0x03, 0x04]);
    final central = find(out, [0x50, 0x4B, 0x01, 0x02]);
    expect([u16(out, local + 10), u16(out, local + 12)], [0, 0x21]);
    expect([u16(out, central + 12), u16(out, central + 14)], [0, 0x21]);
  });

  test('ZIP: A compressed package that can still be parsed normally after stripping (the content matches CRC)', () async {
    const archiveComment = 'packed by jane';
    const entryComment = 'comment for jane';

    final archive = Archive()
      ..comment = archiveComment
      ..addFile(
          ArchiveFile('docs/note.txt', 11, utf8.encode('hello world').toList()))
      ..addFile(ArchiveFile('img.bin', 4, <int>[9, 8, 7, 6]));
    // ⚠️ The types of archive packages are inconsistent: what is written is epoch seconds, what is read is the packaged DOS value,
    // Therefore, it is determined to use the getter lastModDateTime.
    archive.files[0].lastModTime =
        DateTime(2026, 1, 2, 3, 4, 5).millisecondsSinceEpoch ~/ 1000;
    archive.files[0].comment = entryComment;
    archive.files[1].lastModTime =
        DateTime(2024, 6, 7, 8, 9, 10).millisecondsSinceEpoch ~/ 1000;
    final src = Uint8List.fromList(ZipEncoder().encode(archive)!);

    final out = ShareMetadataStripper.strip(src, 'x.zip')!;
    expect(out.length, src.length);

    final back = ZipDecoder().decodeBytes(out);
    expect(back.files.length, 2, reason: 'After stripping it must still be readable as a compressed package');
    expect(back.files[0].name, 'docs/note.txt');
    expect(utf8.decode(back.files[0].content as List<int>), 'hello world',
        reason: 'Content must not be tampered with');
    expect(back.files[1].content as List<int>, [9, 8, 7, 6]);
    expect(back.files[0].lastModDateTime.year, 1980,
        reason: 'The modification time has been reset to zero and the real time is no longer revealed.');
    expect(back.files[1].lastModDateTime.year, 1980);

    // ⚠️ Archive’s ZipDecoder does not parse comments (there is no comment in zip_decoder.dart
    // Related code) ⇒ Comments can only be checked on the original bytes: the length remains unchanged and the content is completely filled with spaces.
    final eocd = find(out, [0x50, 0x4B, 0x05, 0x06]);
    final acLen = u16(out, eocd + 20);
    expect(acLen, utf8.encode(archiveComment).length,
        reason: 'The comment length cannot be changed (if EOCD is changed, it must be changed accordingly)');
    expect(
        out.sublist(eocd + 22, eocd + 22 + acLen).every((b) => b == 0x20),
        isTrue,
        reason: 'Archive comments should be covered by whitespace');
    final cdAt = find(out, [0x50, 0x4B, 0x01, 0x02]);
    final cmtLen = u16(out, cdAt + 32);
    final cmtAt = cdAt + 46 + u16(out, cdAt + 28) + u16(out, cdAt + 30);
    expect(cmtLen, utf8.encode(entryComment).length);
    expect(out.sublist(cmtAt, cmtAt + cmtLen).every((b) => b == 0x20), isTrue,
        reason: 'Entry comments should be covered by spaces');
    expect(latin1.decode(out).contains('jane'), isFalse,
        reason: 'The user name in the comment is not allowed to remain');
  });

  test('ZIP: If it is not a compressed package, it will return null (never change it to other formats)', () {
    expect(ShareMetadataStripper.strip(
        Uint8List.fromList(List<int>.filled(100, 7)), 'x.zip'), isNull);
  });

  // ─── PDF ────────────────────────────────────────────────────────────────

  String buildPdf({
    String info = '/Title (Secret Doc) /Author (Jane Doe)'
        '/Producer (Z3nF113) /CreationDate (D:20260101120000Z)',
    String? xmp,
    String trailerExtra = '/Info 3 0 R',
  }) {
    final xmpObj = xmp == null
        ? ''
        : '4 0 obj\n<< /Type /Metadata /Subtype /XML /Length ${xmp.length} >>\n'
            'stream\n$xmp\nendstream\nendobj\n';
    return '%PDF-1.4\n'
        '1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n'
        '2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n'
        '3 0 obj\n<< $info >>\nendobj\n'
        '$xmpObj'
        'trailer\n<< /Size 5 /Root 1 0 R $trailerExtra >>\n'
        '%%EOF\n';
  }

  const xmpPacket =
      '<?xpacket begin="\ufeff" id="W5M0MpCehiHzreSzNTczkc9d"?>'
      '<x:xmpmeta xmlns:x="adobe:ns:meta/">'
      '<rdf:RDF><rdf:Description xmp:CreatorTool="Z3nF113"/></rdf:RDF>'
      '</x:xmpmeta><?xpacket end="w"?>';

  test('PDF: /Info string and XMP packages are cleared in place, and the length and bracket balance remain unchanged.', () {
    final src = Uint8List.fromList(utf8.encode(buildPdf(xmp: xmpPacket)));
    expect(utf8.decode(src).contains('Jane Doe'), isTrue);

    final out = ShareMetadataStripper.strip(src, 'x.pdf')!;

    expect(out.length, src.length, reason: 'Equal length coverage ⇒ xref offsets are all still correct');
    final text = latin1.decode(out);
    for (final secret in [
      'Secret Doc',
      'Jane Doe',
      'Z3nF113',
      'D:20260101120000Z',
      'xmp:CreatorTool',
      'rdf:Description',
    ]) {
      expect(text.contains(secret), isFalse, reason: '$secret has not been cleared');
    }
    // The structure tag is retained as it is, only the content is changed to spaces.
    expect(text.contains('/Info 3 0 R'), isTrue);
    expect(text.contains('/Subtype /XML'), isTrue);
    expect(text.contains('%PDF-1.4'), isTrue);
    // The balance of brackets/angle brackets remains unchanged (the content is completely covered by spaces, and there are no more unpaired brackets)
    int count(String ch) => ch.allMatches(text).length;
    expect(count('('), count(')'), reason: 'Bracket balancing is broken ⇒ file will fail to parse');
    expect(count('<'), count('>'));
    expect(text.contains('/Title ('), isTrue,
        reason: 'The key name and brackets are there, but the content is empty.');
  });

  test('PDF: Escaped brackets/fake keys in the content will not change the structure.', () {
    final src = Uint8List.fromList(utf8.encode(
        buildPdf(info: r'/Author (a\)b\\c (nested))', trailerExtra: '')));
    final out = ShareMetadataStripper.strip(src, 'x.pdf')!;
    expect(out.length, src.length);
    final text = latin1.decode(out);
    expect(text.contains('nested'), isFalse);
    int count(String ch) => ch.allMatches(text).length;
    expect(count('('), count(')'));
  });

  test('PDF: The encrypted document refuses to be shared safely (the string is ciphertext, and it cannot be said to have been cleaned if it cannot be peeled off)', () {
    final src =
        utf8.encode(buildPdf(trailerExtra: '/Info 3 0 R /Encrypt 9 0 R'));
    expect(ShareMetadataStripper.strip(src, 'x.pdf'), isNull);
  });

  test('PDF: returns null if there is no clear text metadata (do not make a meaningless copy)', () {
    final src = utf8.encode(buildPdf(
        info: '/Type /Catalog', trailerExtra: ''));
    expect(ShareMetadataStripper.strip(src, 'x.pdf'), isNull);
  });

  test('PDF: Returns null if it is not PDF', () {
    expect(
        ShareMetadataStripper.strip(Uint8List.fromList(utf8.encode('hello')),
            'x.pdf'),
        isNull);
  });
}
