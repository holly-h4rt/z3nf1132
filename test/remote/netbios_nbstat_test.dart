// LAN scan "display host name" resolution regression test.
//
// Background (2026-09-19): Users want the scan results to be displayed like the "local network" of similar apps
// Computer name instead of just IP. The method is to send NetBIOS NBSTAT to the responding host after the scan is completed.
// (Node Status Request, UDP 137), get the computer name from the response name table.
//
// Real devices cannot be mocked in unit tests (137 is a privileged port and requires a real NetBIOS server).
// Therefore, the parsing logic of "response message → host name" is pinned separately - this is the part most prone to offset errors:
// ① Each name table is 18 bytes (15 names + 1 suffix + 2 flags)
// ② The group name must be skipped (the workgroup name is also suffixed with 0x00, but the G bit is 1)
// ③ The name of the answer segment is usually 0xC0 0x0C compressed pointer, but the full name may also be repeated
// ④ Truncated/non-NBSTAT packets must return null quietly (exceptions cannot be thrown to bring down the entire scan)

import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/remote/lan_client.dart';

/// Constructs a name table entry: 15-byte space-padded name + suffix + 2-byte flags.
List<int> _entry(String name, int suffix, {bool group = false}) {
  final n = List<int>.filled(15, 0x20);
  for (var i = 0; i < name.length && i < 15; i++) {
    n[i] = name.codeUnitAt(i);
  }
  return [...n, suffix, group ? 0x80 : 0x00, 0x00];
}

/// Construct a NBSTAT response message.
List<int> _nbstatResponse({
  required List<List<int>> entries,
  bool compressAnswerName = true,
}) {
  final question = <int>[
    0x20,
    0x43,
    0x4B,
    ...List<int>.filled(30, 0x41),
    0x00,
    0x00,
    0x21,
    0x00,
    0x01,
  ];
  final rdata = <int>[entries.length, ...entries.expand((e) => e)];
  final answerName = compressAnswerName
      ? <int>[0xC0, 0x0C]
      : question.sublist(0, question.length - 4);
  return <int>[
    0x12,
    0x34, // transaction id
    0x84,
    0x00, // flags
    0x00,
    0x01, // QDCOUNT
    0x00,
    0x01, // ANCOUNT
    0x00,
    0x00, // NSCOUNT
    0x00,
    0x00, // ARCOUNT
    ...question,
    ...answerName,
    0x00,
    0x21, // TYPE = NBSTAT
    0x00,
    0x01, // CLASS = IN
    0x00,
    0x00,
    0x00,
    0x00, // TTL
    (rdata.length >> 8) & 0xFF,
    rdata.length & 0xFF,
    ...rdata,
  ];
}

void main() {
  group('NetBIOS NBSTAT response parsing', () {
    test('Resolve unique computer names with suffix 0x00', () {
      final data = _nbstatResponse(entries: [
        _entry('Z3NF113-NAS', 0x00),
        _entry('WORKGROUP', 0x00, group: true),
      ]);
      expect(LanClient.parseNbstatNameForTest(data), 'Z3NF113-NAS');
    });

    test('The group name (workgroup) is skipped, but the subsequent computer name is still obtained.', () {
      final data = _nbstatResponse(entries: [
        _entry('WORKGROUP', 0x00, group: true),
        _entry('DESKTOP-7K3', 0x00),
        _entry('DESKTOP-7K3', 0x20),
      ]);
      expect(LanClient.parseNbstatNameForTest(data), 'DESKTOP-7K3');
    });

    test('Fallback to 0x20 service name when there is no 0x00 unique entry', () {
      final data = _nbstatResponse(entries: [
        _entry('WORKGROUP', 0x00, group: true),
        _entry('MYNAS', 0x20),
      ]);
      expect(LanClient.parseNbstatNameForTest(data), 'MYNAS');
    });

    test('Answer segment names can also be parsed uncompressed (repeat full name)', () {
      final data = _nbstatResponse(
        entries: [_entry('OPENWRT', 0x00)],
        compressAnswerName: false,
      );
      expect(LanClient.parseNbstatNameForTest(data), 'OPENWRT');
    });

    test('Empty name list / non-NBSTAT response (ANCOUNT=0) returns null', () {
      final noAnswer = _nbstatResponse(entries: []);
      noAnswer[7] = 0; // ANCOUNT = 0
      expect(LanClient.parseNbstatNameForTest(noAnswer), isNull);

      expect(
        LanClient.parseNbstatNameForTest(_nbstatResponse(entries: [])),
        isNull,
      );
    });

    test('When the message is truncated or abnormal, null is returned silently and no exception is thrown.', () {
      expect(LanClient.parseNbstatNameForTest(const <int>[]), isNull);
      expect(LanClient.parseNbstatNameForTest(List<int>.filled(13, 0)), isNull);

      final full = _nbstatResponse(entries: [_entry('ABC', 0x00)]);
      expect(LanClient.parseNbstatNameForTest(full.sublist(0, 30)), isNull);
      expect(LanClient.parseNbstatNameForTest(full.sublist(0, 58)), isNull);
    });
  });
}
