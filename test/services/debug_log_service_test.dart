import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/debug_log_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final DebugLogService service = DebugLogService.instance;

  setUp(service.resetForTest);

  test('redacts URL credentials, secret values and bearer tokens', () {
    expect(
      DebugLogService.redact('open https://user:secret@example.com/x'),
      'open https://user:***@example.com/x',
    );
    expect(
      DebugLogService.redact('ftp://user:pass@host/path'),
      'ftp://user:***@host/path',
    );
    expect(DebugLogService.redact('password=hunter2'), 'password=***');
    expect(
      DebugLogService.redact('Authorization: Bearer abc.def'),
      'Authorization: Bearer ***',
    );
  });

  test('splits multi-line messages and trims trailing whitespace', () {
    service.addAppLine('one\n two  \n');
    expect(service.appLines.map((DebugLogLine line) => line.text), <String>[
      'one',
      ' two',
    ]);
  });

  test('caps the buffer and counts dropped lines', () {
    for (int i = 0; i < DebugLogService.maxAppLines + 5; i++) {
      service.addAppLine('line $i');
    }
    expect(service.appLines.length, DebugLogService.maxAppLines);
    expect(service.appLines.first.text, 'line 5');
    expect(
      service.appLines.last.text,
      'line ${DebugLogService.maxAppLines + 4}',
    );
    expect(service.droppedAppLines, 5);
  });

  test('clear empties the buffer', () {
    service.addAppLine('x');
    service.clearAppLines();
    expect(service.appLines, isEmpty);
    expect(service.droppedAppLines, 0);
  });

  test('logcat is unavailable off Android', () async {
    final LogcatSnapshot snapshot = await service.readLogcat();
    expect(snapshot.ok, isFalse);
    expect(snapshot.lines, isEmpty);
    expect(snapshot.error, contains('Android'));
  });

  test('zone print hook captures print and debugPrint', () async {
    await runZonedGuarded(
      () async {
        // ignore: avoid_print
        print('from print');
        debugPrint('from debugPrint');
        // debugPrintThrottled flushes on a one-second timer.
        await Future<void>.delayed(const Duration(milliseconds: 1200));
      },
      (Object error, StackTrace stackTrace) {},
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) {
          service.addAppLine(line);
          parent.print(zone, line);
        },
      ),
    );

    final Iterable<String> texts = service.appLines.map(
      (DebugLogLine line) => line.text,
    );
    expect(texts, contains('from print'));
    expect(texts, contains('from debugPrint'));
  });
}
