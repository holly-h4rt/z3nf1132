import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/embedded_lyrics_service.dart';
import 'package:z3nf113/services/lyric_parser.dart';

/// Construct ID3v2.3 frame
Uint8List _id3Frame(String id, Uint8List content) {
  final b = BytesBuilder();
  b.add(ascii.encode(id));
  final size = ByteData(4)..setUint32(0, content.length, Endian.big);
  b.add(size.buffer.asUint8List());
  b.add(Uint8List.fromList([0x00, 0x00])); // flags
  b.add(content);
  return b.toBytes();
}

/// Construct a complete ID3v2.3 tag
Uint8List _id3v23(List<Uint8List> frames) {
  final body = BytesBuilder();
  for (final f in frames) {
    body.add(f);
  }
  final bodyBytes = body.toBytes();

  final head = BytesBuilder();
  head.add(ascii.encode('ID3'));
  head.add(Uint8List.fromList([0x03, 0x00, 0x00])); // v2.3, no flag
  final size = ByteData(4);
  final s = bodyBytes.length;
  size.setUint32(0, ((s >> 21) & 0x7F) << 24 | ((s >> 14) & 0x7F) << 16 | ((s >> 7) & 0x7F) << 8 | (s & 0x7F), Endian.big);
  head.add(size.buffer.asUint8List());
  head.add(bodyBytes);
  return head.toBytes();
}

void main() {
  late Directory tmp;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('embedded_lyrics_test');
  });
  tearDown(() {
    tmp.deleteSync(recursive: true);
  });

  String file(String name, List<int> bytes) {
    final f = File('${tmp.path}/$name');
    f.writeAsBytesSync(bytes);
    return f.path;
  }

  test('MP3: ID3v2.3 USLT embedded LRC text', () {
    const lrc = '[ti:Test]\n[00:01.00]Line one\n[00:05.50]Line two\n[00:10.00]Line three\n';
    final uslt = BytesBuilder();
    uslt.add(Uint8List.fromList([0x03])); // UTF-8
    uslt.add(ascii.encode('chi'));
    uslt.add(Uint8List.fromList([0x00])); // empty descriptor
    uslt.add(utf8.encode(lrc));

    final mp3 = BytesBuilder();
    mp3.add(_id3v23([_id3Frame('USLT', uslt.toBytes())]));
    // Add a fake MPEG header to make the file look like MP3
    mp3.add(Uint8List.fromList([0xFF, 0xFB, 0x90, 0x00]) + List.filled(400, 0x11));

    final lyrics = EmbeddedLyricsService.extractSync(file('a.mp3', mp3.toBytes()));
    expect(lyrics, isNotNull);
    expect(lyrics!.length, 3);
    expect(lyrics[0].timestamp, const Duration(milliseconds: 1000));
    expect(lyrics[1].text, 'Line two');
  });

  test('MP3: ID3v2.4 SYLT sync lyrics to LRC parsing', () {
    // encoding(1) + language(3) + time format(1, 2=milliseconds) + content type(1) + descriptor + row + timestamp
    final sylt = BytesBuilder();
    sylt.add(Uint8List.fromList([0x03])); // UTF-8
    sylt.add(ascii.encode('eng'));
    sylt.add(Uint8List.fromList([0x02])); // millisecond
    sylt.add(Uint8List.fromList([0x01])); // lyrics
    sylt.add(Uint8List.fromList([0x00])); // empty descriptor

    void row(String text, int ms) {
      sylt.add(utf8.encode(text));
      sylt.add(Uint8List.fromList([0x00]));
      final ts = ByteData(4)..setUint32(0, ms, Endian.big);
      sylt.add(ts.buffer.asUint8List());
    }

    row('hello', 2000);
    row('world', 6500);

    final mp3 = BytesBuilder();
    mp3.add(_id3v23([_id3Frame('SYLT', sylt.toBytes())]));
    mp3.add(Uint8List.fromList([0xFF, 0xFB, 0x90, 0x00]) + List.filled(400, 0x22));

    final lyrics = EmbeddedLyricsService.extractSync(file('b.mp3', mp3.toBytes()));
    expect(lyrics, isNotNull);
    expect(lyrics!.length, 2);
    expect(lyrics[0].timestamp, const Duration(milliseconds: 2000));
    expect(lyrics[0].text, 'hello');
    expect(lyrics[1].timestamp, const Duration(milliseconds: 6500));
  });

  test('MP3: Returns null if no embedded lyrics', () {
    final mp3 = Uint8List.fromList([0xFF, 0xFB, 0x90, 0x00] + List.filled(1000, 0x33));
    expect(EmbeddedLyricsService.extractSync(file('c.mp3', mp3)), isNull);
  });

  test('FLAC: Vorbis Comment LYRICS field', () {
    final vendor = utf8.encode('test');
    final entry = utf8.encode('LYRICS=[00:02.00]flac line one\n[00:04.00]flac line two');

    final comment = BytesBuilder();
    final vd = ByteData(4)..setUint32(0, vendor.length, Endian.little);
    comment.add(vd.buffer.asUint8List());
    comment.add(vendor);
    final cd = ByteData(4)..setUint32(0, 1, Endian.little);
    comment.add(cd.buffer.asUint8List());
    final ed = ByteData(4)..setUint32(0, entry.length, Endian.little);
    comment.add(ed.buffer.asUint8List());
    comment.add(entry);
    final commentBytes = comment.toBytes();

    final flac = BytesBuilder();
    flac.add(ascii.encode('fLaC'));
    // STREAMINFO block (type 0, not last) 34 bytes
    flac.add(Uint8List.fromList([0x00, 0x00, 0x00, 0x22]) + List.filled(34, 0));
    // VORBIS_COMMENT blocks (type 4, last block 0x84)
    flac.add(Uint8List.fromList([0x84, (commentBytes.length >> 16) & 0xFF, (commentBytes.length >> 8) & 0xFF, commentBytes.length & 0xFF]));
    flac.add(commentBytes);

    final lyrics = EmbeddedLyricsService.extractSync(file('d.flac', flac.toBytes()));
    expect(lyrics, isNotNull);
    expect(lyrics!.length, 2);
    expect(lyrics[0].text, 'flac line one');
    expect(lyrics[1].timestamp, const Duration(milliseconds: 4000));
  });

  test('FLAC with ID3 prefix + lowercase keyname variant', () {
    final vendor = utf8.encode('test');
    final entry = utf8.encode('lyrics:eng=[00:02.50]id3flac one\n[00:05.00]id3flac two');
    final comment = BytesBuilder();
    final vd = ByteData(4)..setUint32(0, vendor.length, Endian.little);
    comment.add(vd.buffer.asUint8List());
    comment.add(vendor);
    final cd = ByteData(4)..setUint32(0, 1, Endian.little);
    comment.add(cd.buffer.asUint8List());
    final ed = ByteData(4)..setUint32(0, entry.length, Endian.little);
    comment.add(ed.buffer.asUint8List());
    comment.add(entry);
    final cb = comment.toBytes();

    final flacBody = BytesBuilder();
    flacBody.add(ascii.encode('fLaC'));
    flacBody.add(Uint8List.fromList([0x00, 0x00, 0x00, 0x22]) + List.filled(34, 0));
    flacBody.add(Uint8List.fromList([0x84, (cb.length >> 16) & 0xFF, (cb.length >> 8) & 0xFF, cb.length & 0xFF]));
    flacBody.add(cb);

    // Prefixed with an ID3v2.3 containing TIT2 (no lyrics)
    final tit2 = utf8.encode('Test Song');
    final id3 = BytesBuilder();
    final body = BytesBuilder();
    body.add(ascii.encode('TIT2'));
    final fs = ByteData(4)..setUint32(0, tit2.length, Endian.big);
    body.add(fs.buffer.asUint8List());
    body.add(Uint8List.fromList([0, 0]));
    body.add(tit2);
    final bb = body.toBytes();
    id3.add(ascii.encode('ID3'));
    id3.add(Uint8List.fromList([0x03, 0x00, 0x00]));
    final s = bb.length;
    id3.add(Uint8List.fromList([((s >> 21) & 0x7F), ((s >> 14) & 0x7F), ((s >> 7) & 0x7F), (s & 0x7F)]));
    id3.add(bb);

    final full = BytesBuilder();
    full.add(id3.toBytes());
    full.add(flacBody.toBytes());

    final lyrics = EmbeddedLyricsService.extractSync(file('i.flac', full.toBytes()));
    expect(lyrics, isNotNull);
    expect(lyrics!.length, 2);
    expect(lyrics[0].text, 'id3flac one');
    expect(lyrics[0].timestamp, const Duration(milliseconds: 2500));
  });

  test('OGG Opus: OpusTags LYRICS field', () {
    final vendor = utf8.encode('opus-test');
    final entry = utf8.encode('UNSYNCEDLYRICS=[00:01.00]opus one\n[00:03.00]opus two');

    final tags = BytesBuilder();
    tags.add(ascii.encode('OpusTags'));
    final vd = ByteData(4)..setUint32(0, vendor.length, Endian.little);
    tags.add(vd.buffer.asUint8List());
    tags.add(vendor);
    final cd = ByteData(4)..setUint32(0, 1, Endian.little);
    tags.add(cd.buffer.asUint8List());
    final ed = ByteData(4)..setUint32(0, entry.length, Endian.little);
    tags.add(ed.buffer.asUint8List());
    tags.add(entry);

    final oggPage = BytesBuilder();
    oggPage.add(ascii.encode('OggS'));
    oggPage.add(Uint8List.fromList(List.filled(22, 0)));
    oggPage.add(Uint8List.fromList([1, 0])); // 1 segment
    oggPage.add(Uint8List.fromList([tags.toBytes().length & 0xFF]));
    oggPage.add(tags.toBytes());

    final lyrics = EmbeddedLyricsService.extractSync(file('e.opus', oggPage.toBytes()));
    expect(lyrics, isNotNull);
    expect(lyrics!.length, 2);
    expect(lyrics[1].text, 'opus two');
  });

  test('M4A: ©lyr atoms', () {
    Uint8List atom(String type, List<int> payload) {
      final b = BytesBuilder();
      final size = ByteData(4)..setUint32(0, 8 + payload.length, Endian.big);
      b.add(size.buffer.asUint8List());
      b.add(ascii.encode(type));
      b.add(payload);
      return b.toBytes();
    }

    final lyricsText = utf8.encode('[00:02.00]m4a one\n[00:06.00]m4a two');
    final dataAtom = atom('data', [0, 0, 0, 1, 0, 0, 0, 0] + lyricsText);
    final lyrAtom = BytesBuilder();
    final lyrSize = ByteData(4)..setUint32(0, 8 + dataAtom.length, Endian.big);
    lyrAtom.add(lyrSize.buffer.asUint8List());
    lyrAtom.add(Uint8List.fromList([0xA9, 0x6C, 0x79, 0x72])); // ©lyr
    lyrAtom.add(dataAtom);

    final ilst = atom('ilst', lyrAtom.toBytes());
    final meta = BytesBuilder();
    final metaSize = ByteData(4)..setUint32(0, 8 + 4 + ilst.length, Endian.big);
    meta.add(metaSize.buffer.asUint8List());
    meta.add(ascii.encode('meta'));
    meta.add(Uint8List.fromList([0, 0, 0, 0])); // version/flags
    meta.add(ilst);
    final udta = atom('udta', meta.toBytes());
    final moov = atom('moov', udta);

    final m4a = BytesBuilder();
    m4a.add(Uint8List.fromList([0, 0, 0, 16]));
    m4a.add(ascii.encode('ftyp'));
    m4a.add(ascii.encode('M4A '));
    m4a.add(Uint8List.fromList([0, 0, 0, 0]));
    m4a.add(moov);

    final lyrics = EmbeddedLyricsService.extractSync(file('f.m4a', m4a.toBytes()));
    expect(lyrics, isNotNull);
    expect(lyrics!.length, 2);
    expect(lyrics[0].text, 'm4a one');
  });

  test('WAV: embedded ID3 chunk', () {
    const lrc = '[00:01.00]wav line\n[00:03.00]wav line two\n';
    final uslt = BytesBuilder();
    uslt.add(Uint8List.fromList([0x03]));
    uslt.add(ascii.encode('chi'));
    uslt.add(Uint8List.fromList([0x00]));
    uslt.add(utf8.encode(lrc));

    final id3 = _id3v23([_id3Frame('USLT', uslt.toBytes())]);
    final chunk = BytesBuilder();
    chunk.add(ascii.encode('id3 '));
    final sz = ByteData(4)..setUint32(0, id3.length, Endian.little);
    chunk.add(sz.buffer.asUint8List());
    chunk.add(id3);

    final wav = BytesBuilder();
    wav.add(ascii.encode('RIFF'));
    final riffSize = ByteData(4)..setUint32(0, 4 + 8 + chunk.toBytes().length, Endian.little);
    wav.add(riffSize.buffer.asUint8List());
    wav.add(ascii.encode('WAVE'));
    wav.add(chunk.toBytes());

    final lyrics = EmbeddedLyricsService.extractSync(file('g.wav', wav.toBytes()));
    expect(lyrics, isNotNull);
    expect(lyrics!.length, 2);
    expect(lyrics[0].text, 'wav line');
  });

  test('Pure music placeholder text still returns null (please submit it to the upper level for online search/placement prompt)', () {
    // Plain text without timestamp → Unsynchronized lyrics
    final uslt = BytesBuilder();
    uslt.add(Uint8List.fromList([0x03]));
    uslt.add(ascii.encode('chi'));
    uslt.add(Uint8List.fromList([0x00]));
    uslt.add(utf8.encode('This is plain text lyrics without timestamps'));

    final mp3 = BytesBuilder();
    mp3.add(_id3v23([_id3Frame('USLT', uslt.toBytes())]));
    mp3.add(Uint8List.fromList([0xFF, 0xFB, 0x90, 0x00]) + List.filled(400, 0x44));

    final path = file('h.mp3', mp3.toBytes());
    final lyrics = EmbeddedLyricsService.extractSync(path);
    expect(lyrics, isNull);
    // By the way, I confirmed that LyricParser cannot parse plain text (behavior consistency)
    expect(LyricParser.parse('This is plain text lyrics without timestamps'), isEmpty);
  });

  // ── Milliseconds verbatim format (KRC plaintext variant)──

  Uint8List vcBlock(List<String> entries) {
    final bb = BytesBuilder();
    final vendor = utf8.encode('test');
    final vlen = ByteData(4)..setUint32(0, vendor.length, Endian.little);
    bb.add(vlen.buffer.asUint8List());
    bb.add(vendor);
    final cnt = ByteData(4)..setUint32(0, entries.length, Endian.little);
    bb.add(cnt.buffer.asUint8List());
    for (final e in entries) {
      final eb = utf8.encode(e);
      final len = ByteData(4)..setUint32(0, eb.length, Endian.little);
      bb.add(len.buffer.asUint8List());
      bb.add(eb);
    }
    return bb.toBytes();
  }

  Uint8List flacWith(List<String> entries) {
    final bb = BytesBuilder();
    bb.add(utf8.encode('fLaC'));
    bb.add(Uint8List.fromList([0x00]) + Uint8List.fromList([0x00, 0x00, 0x22]));
    bb.add(List.filled(34, 0x00));
    final vc = vcBlock(entries);
    bb.add(Uint8List.fromList([0x84, (vc.length >> 16) & 0xFF, (vc.length >> 8) & 0xFF, vc.length & 0xFF]));
    bb.add(vc);
    bb.add(List.filled(200, 0x11));
    return bb.toBytes();
  }
  test('LyricParser: millisecond verbatim format (Kugou KRC plain text / soda export variant)', () {
    const lrc = '[ti:Test Song]\n'
        '[ar:Test Artist]\n'
        '[offset:0]\n'
        '[795,4678]A(795,285)B(1080,282)C(1362,248)D(1610,286) - (4982,15)E(4997,45)F(5042,188)G(5230,243)\n'
        '[5473,1265]H(5473,225):(5698,0)I(5698,214)J(5912,205)\n'
        '[16886,7506]Missing you, looking back\n';
    final lines = LyricParser.parse(lrc);
    expect(lines.length, 3);
    expect(lines[0].timestamp.inMilliseconds, 795);
    expect(lines[0].hasWordTimestamps, isTrue);
    expect(lines[0].text, 'ABCD-EFG');
    expect(lines[0].words![0].text, 'A');
    expect(lines[0].words![0].timestamp.inMilliseconds, 795);
    expect(lines[0].words![1].text, 'B');
    expect(lines[0].words![1].timestamp.inMilliseconds, 1080);
    expect(lines[0].words![4].text, '-');
    expect(lines[0].words![4].timestamp.inMilliseconds, 4982);
    expect(lines[1].timestamp.inMilliseconds, 5473);
    expect(lines[1].text, 'H:IJ');
    expect(lines[1].words!.length, 4);
    expect(lines[2].text, 'Missing you, looking back');
    expect(lines[2].hasWordTimestamps, isFalse);
  });

  test('LyricParser: Standard LRC / Enhanced LRC / Multiple Timestamp Regression', () {
    final lrc = LyricParser.parse('[00:01.00]Line one\n[00:05.50]Line two\n');
    expect(lrc.length, 2);
    expect(lrc[0].timestamp.inMilliseconds, 1000);
    expect(lrc[1].text, 'Line two');

    final elrc = LyricParser.parse('[00:01.00]<00:01.00>H<00:01.50>i\n');
    expect(elrc.length, 1);
    expect(elrc[0].hasWordTimestamps, isTrue);
    expect(elrc[0].words!.length, 2);

    final multi = LyricParser.parse('[00:01.00][00:05.00]Repeated lyric\n');
    expect(multi.length, 2);
    expect(multi[0].timestamp.inMilliseconds, 1000);
    expect(multi[1].timestamp.inMilliseconds, 5000);

    // Ordinary bracket numbers should not be mistaken for millisecond literal logic (take the original path when there is no [ms,ms] line stamp)
    final paren = LyricParser.parse('[00:01.00]This question(123,456) matters\n');
    expect(paren.length, 1);
    expect(paren[0].text.contains('(123,456)'), isTrue);
  });

  test('FLAC: Vorbis LYRICS can be parsed in millisecond verbatim format (real scene regression)', () {
    final path = file('i.flac', flacWith([
      'TITLE=Test Song',
      'ARTIST=Test Artist',
      'LYRICS=[795,4678]A(795,285)B(1080,282)C(1362,248)\n[5473,1265]Second line text\n',
    ]));
    final lyrics = EmbeddedLyricsService.extractSync(path);
    expect(lyrics, isNotNull);
    expect(lyrics!.length, 2);
    expect(lyrics[0].timestamp.inMilliseconds, 795);
    expect(lyrics[0].hasWordTimestamps, isTrue);
  });

  test('readTagsSync: FLAC Vorbis basic tags (ALBUMARTIST does not support ARTIST)', () {
    final path = file('j.flac', flacWith([
      'ALBUMARTIST=Album Artist',
      'ARTIST=Real Artist',
      'TITLE=Test Title',
    ]));
    final tags = EmbeddedLyricsService.readTagsSync(path);
    expect(tags, isNotNull);
    expect(tags!.artist, 'Real Artist');
    expect(tags.title, 'Test Title');
  });

  test('diagnoseSync: Distinguish between "File does not exist" and "There are tags but no lyrics"', () {
    final missing = EmbeddedLyricsService.diagnoseSync(
      '${Directory.systemTemp.path}/z3nf113-no-such-audio.flac',
    );
    expect(missing, contains('File not found'));

    // TITLE/ARTIST only, FLAC without LYRICS: magic number and no lyrics tag should be reported
    final path = file('k.flac', flacWith([
      'TITLE=No Lyrics Title',
      'ARTIST=No Lyrics Artist',
    ]));
    final diag = EmbeddedLyricsService.diagnoseSync(path);
    expect(diag, contains('fLaC'));
    expect(diag, contains('no lyrics tag'));
  });
}
