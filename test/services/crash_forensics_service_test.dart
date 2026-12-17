import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/services/crash_forensics_service.dart';

/// Regression testing for crash forensics (Dart side).
///
/// Pinned invariants:
/// * [CrashForensicsResult.parse] MUST NOT throw an exception on **any** input - it runs on the startup path,
/// Once the format of the natively returned string changes (or differs between multiple platforms), throwing an exception is equivalent to "obtaining evidence and causing the startup to hang";
/// * The criterion for prompting the user can only be "there is indeed an abnormal exit report in the public directory and it has not been prompted yet."
/// ([CrashForensicsService.listExitReports] + `selectUnnotified`). **cannot**
/// Then use "Number of new copies this time" - once the report directory is cleaned/manually deleted, the same report will be deleted every time it is started.
/// Re-export and repeat the prompt (actual measurement on 2026-09-25; see `CacheCleanService` class annotation for details);
/// * [CrashForensicsService.recordError] **Must place the order**, and **will not sell out if the order fails**
/// (If evidence collection becomes a new source of collapse, it will completely put the cart before the horse).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.n1g31.z3nf113/crash_forensics');
  late List<MethodCall> nativeCalls;

  setUp(() {
    nativeCalls = <MethodCall>[];
    // ⚠️ The throttling state is **static** (process level). If you are not clear, the rule of "only one copy of the same error"
    // It will take effect across use cases, and subsequent use cases will fail inexplicably because they are "suppressed by the previous use case".
    CrashForensicsService.resetThrottle();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          nativeCalls.add(call);
          return 'ok:1:0:0:/fake';
        });
  });

  tearDown(() {
    CrashForensicsService.publicDirOverride = null;
    CrashForensicsService.environmentLineOverride = null;
    CrashForensicsService.resetThrottle();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('CrashForensicsResult.parse', () {
    test('null / empty string → no report and no throwing', () {
      for (final raw in <String?>[null, '']) {
        final r = CrashForensicsResult.parse(raw);
        expect(r.newReports, 0);
        expect(r.hasNewReport, isFalse);
      }
    });

    test('no-reports (never crashed) → no reports', () {
      final r = CrashForensicsResult.parse('no-reports');
      expect(r.newReports, 0);
      expect(r.hasNewReport, isFalse);
      expect(r.error, isNull, reason: '"Not crashing" is not a mistake and should not be regarded as a failure.');
    });

    test('ok:<new>:<skip>:<suppress>:<directory> → parse item by item', () {
      final r = CrashForensicsResult.parse(
        'ok:3:5:2:/storage/emulated/0/Z3nF113/crash',
      );
      expect(r.newReports, 3);
      expect(r.skipped, 5);
      expect(r.suppressed, 2);
      expect(r.dir, '/storage/emulated/0/Z3nF113/crash');
      expect(r.hasNewReport, isTrue);
      expect(r.error, isNull);
    });

    test('Added as 0 → do not prompt user (idempotent key)', () {
      final r = CrashForensicsResult.parse(
        'ok:0:7:0:/storage/emulated/0/Z3nF113/crash',
      );
      expect(r.newReports, 0);
      expect(r.hasNewReport, isFalse,
          reason: 'If the report already exists and it is still judged as "new report", the user will be prompted once every time it is started.');
      expect(r.skipped, 7);
    });

    test('All are suppressed (the user has deleted them) → No new additions, but suppressed are counted accurately', () {
      final r = CrashForensicsResult.parse(
        'ok:0:0:15:/storage/emulated/0/Z3nF113/crash',
      );
      expect(r.newReports, 0);
      expect(r.suppressed, 15);
      expect(
        r.dir,
        '/storage/emulated/0/Z3nF113/crash',
        reason: '"The user\'s deleted items have not been revived" is a normal result, and the directory information should not be lost.',
      );
    });

    test('Even if the directory contains colons, it cannot be cut off (split by the first 4 delimiters)', () {
      final r = CrashForensicsResult.parse('ok:1:0:0:C:/Users/x/Z3nF113/crash');
      expect(r.newReports, 1);
      expect(r.dir, 'C:/Users/x/Z3nF113/crash');
    });

    test('mkdir-failed → considered failed and no new additions', () {
      final r = CrashForensicsResult.parse('mkdir-failed:/storage/emulated/0/Z3nF113/crash');
      expect(r.newReports, 0);
      expect(r.hasNewReport, isFalse);
      expect(r.error, isNotNull);
    });

    test('error:... → Treat as failure and no new additions', () {
      final r = CrashForensicsResult.parse('error:SecurityException:denied');
      expect(r.newReports, 0);
      expect(r.error, contains('SecurityException'));
    });

    test('Unrecognizable ok form → degenerates into "no new addition" instead of throwing', () {
      final r = CrashForensicsResult.parse('ok:???');
      expect(r.newReports, 0);
      expect(r.hasNewReport, isFalse);
      expect(r.raw, 'ok:???');
    });

    test('Any garbage input will not be thrown away', () {
      for (final raw in ['wtf', ':::', 'ok:::', 'ok:1:2:']) {
        expect(() => CrashForensicsResult.parse(raw), returnsNormally,
            reason: 'Parsing on startup path is not allowed throw: $raw');
      }
    });
  });

  group('buildDartErrorReport', () {
    test('The body contains type, error, stack and time', () {
      final body = CrashForensicsService.buildDartErrorReport(
        kind: 'FlutterError',
        error: 'boom',
        stack: StackTrace.fromString('#0 foo'),
        now: DateTime.parse('2026-09-23T22:30:00.000'),
      );
      expect(body, contains('FlutterError'));
      expect(body, contains('boom'));
      expect(body, contains('#0 foo'));
      expect(body, contains('2026-09-23T22:30:00.000'));
      expect(body, contains('Z3nF113 Crash Forensics'));
    });

    test('When there is no stack, write "no stack" instead of leaving it blank.', () {
      final body = CrashForensicsService.buildDartErrorReport(
        kind: 'zone',
        error: 'x',
        stack: null,
        now: DateTime(2026, 9, 23),
      );
      expect(body, contains('(no stack)'));
    });

    test('Overly long stacks are truncated and marked with the original length (content is not lost silently)', () {
      final long = 'A' * 5000;
      final body = CrashForensicsService.buildDartErrorReport(
        kind: 'zone',
        error: 'x',
        stack: StackTrace.fromString(long),
        now: DateTime(2026, 9, 23),
        maxStackChars: 100,
      );
      expect(body, contains('truncated'));
      expect(body, contains('original length 5000'));
      expect(body.contains('A' * 200), isFalse, reason: 'indeed truncated');
    });

    test('Write "version + model" in the header, so readers no longer have to look for it in other documents.', () {
      final body = CrashForensicsService.buildDartErrorReport(
        kind: 'FlutterError',
        error: 'x',
        stack: null,
        now: DateTime(2026, 9, 25),
        environmentLine:
            'apk=3.0.0@09-25 15:20  |  vivo V2054A · Android 11 (SDK 30)',
      );
      expect(body, contains('apk=3.0.0@09-25 15:20'));
      expect(body, contains('vivo V2054A'));
      expect(
        body.contains('exit_*.txt file in the same directory'),
        isFalse,
        reason: 'After the report can self-certify its version, readers should not be asked to find it in other documents (the root cause of the ambiguity on 2026-09-25)',
      );
    });

    test('If you can\'t get the environment row, write "unknown" truthfully without leaving it blank or throwing it away.', () {
      final body = CrashForensicsService.buildDartErrorReport(
        kind: 'zone',
        error: 'x',
        stack: null,
        now: DateTime(2026, 9, 25),
      );
      expect(body, contains('(Unknown'));
    });

    test('suppressedCount > 0 indicates the number of suppressions; when it is 0, the entire line does not appear', () {
      final withSuppress = CrashForensicsService.buildDartErrorReport(
        kind: 'zone',
        error: 'x',
        stack: null,
        now: DateTime(2026, 9, 25),
        suppressedCount: 7,
      );
      expect(withSuppress, contains('suppressed 7 times'));

      final plain = CrashForensicsService.buildDartErrorReport(
        kind: 'zone',
        error: 'x',
        stack: null,
        now: DateTime(2026, 9, 25),
      );
      expect(plain.contains('Repeat:'), isFalse);
    });
  });

  group('truncate', () {
    test('The short text is returned as is', () {
      expect(CrashForensicsService.truncate('abc', 10), 'abc');
    });

    test('null in null out', () {
      expect(CrashForensicsService.truncate(null, 10), isNull);
    });

    test('No truncation when exactly equal to the upper limit (boundary)', () {
      expect(CrashForensicsService.truncate('abcd', 4), 'abcd');
    });
  });

  group('recordError placement', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('zf_crash_');
      CrashForensicsService.publicDirOverride = tmp.path;
    });

    tearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('Write dart_error_*.txt, the content contains type/error/stack', () {
      CrashForensicsService.recordError(
        'FlutterError',
        'something broke',
        StackTrace.fromString('#0 line'),
      );

      final files = tmp
          .listSync()
          .whereType<File>()
          .where((f) => p.basename(f.path).startsWith('dart_error_'))
          .toList();
      expect(files, hasLength(1), reason: 'Each error should be reported');
      final text = files.single.readAsStringSync();
      expect(text, contains('FlutterError'));
      expect(text, contains('something broke'));
      expect(text, contains('#0 line'));
    });

    test('The directory is automatically created when it does not exist (it will be dropped on the first crash)', () {
      final nested = p.join(tmp.path, 'a', 'b');
      CrashForensicsService.publicDirOverride = nested;

      CrashForensicsService.recordError('zone', 'e', null);

      expect(Directory(nested).existsSync(), isTrue);
      expect(
        Directory(nested)
            .listSync()
            .whereType<File>()
            .any((f) => p.basename(f.path).startsWith('dart_error_')),
        isTrue,
      );
    });

    test('When the disk placement fails, it will not be thrown out, and it will fall back to the original cover (write a private directory)', () async {
      // Injection method: Point the archive directory to an illegal path whose "parent is a file" → directory creation will inevitably fail.
      final blocker = File(p.join(tmp.path, 'blocker'))..writeAsStringSync('x');
      CrashForensicsService.publicDirOverride = p.join(blocker.path, 'sub');

      expect(
        () => CrashForensicsService.recordError('zone', 'e', null),
        returnsNormally,
        reason: 'Forensics must not become a new source of crashes',
      );

      // Asynchronously wait for the call to "return to native" to complete
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        nativeCalls.any((c) => c.method == 'recordDartError'),
        isTrue,
        reason: 'When the public directory is not writable, you should hand over the original written private directory (no permissions required, it must be writable)',
      );
      final call = nativeCalls.firstWhere((c) => c.method == 'recordDartError');
      final args = call.arguments as Map<Object?, Object?>;
      expect(args['kind'], 'zone');
      expect(args['message'], 'e');
    });

    test('When the placement is successful, the original will not be disturbed (one less channel round trip)', () async {
      CrashForensicsService.recordError('zone', 'e', null);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(nativeCalls.any((c) => c.method == 'recordDartError'), isFalse);
    });

    test('The same error occurs 12 times in a row → only 1 copy is lost (actual test scenario on 2026-09-25)', () {
      final stack = StackTrace.fromString('#0 A\n#1 B\n#2 C');
      for (var i = 0; i < 12; i++) {
        CrashForensicsService.recordError('FlutterError', 'null check', stack);
      }
      final files = tmp
          .listSync()
          .whereType<File>()
          .where((f) => p.basename(f.path).startsWith('dart_error_'))
          .toList();
      expect(files, hasLength(1),
          reason: 'The synchronous writing disk cannot be maxed out by the same error (actually 12 copies were flushed in 4 minutes)');
    });

    test('Different bugs will each get one copy (noise reduction cannot swallow other bugs)', () {
      CrashForensicsService.recordError(
          'FlutterError', 'e1', StackTrace.fromString('#0 A'));
      CrashForensicsService.recordError(
          'FlutterError', 'e2', StackTrace.fromString('#0 B'));
      CrashForensicsService.recordError(
          'runZonedGuarded', 'e1', StackTrace.fromString('#0 A'));
      final files = tmp
          .listSync()
          .whereType<File>()
          .where((f) => p.basename(f.path).startsWith('dart_error_'))
          .toList();
      expect(files, hasLength(3));
    });

    test('When suppressed, it does not write to the disk and does not disturb the native', () async {
      CrashForensicsService.recordError('zone', 'e', null);
      nativeCalls.clear();
      CrashForensicsService.recordError('zone', 'e', null); // Repeat within window
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        tmp
            .listSync()
            .whereType<File>()
            .where((f) => p.basename(f.path).startsWith('dart_error_')),
        hasLength(1),
      );
      expect(nativeCalls, isEmpty, reason: 'To restrain is to not give up at all. You should not retreat to the original trap.');
    });
  });

  group('checkPreviousExit', () {
    test('Return parsing results when natively available', () async {
      final r = await CrashForensicsService.checkPreviousExit();
      expect(r, isNotNull);
      expect(r!.newReports, 1);
      expect(nativeCalls.single.method, 'exportToPublicDir');
    });

    test('Returns null when native error is thrown instead of hanging the startup', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'BOOM');
      });
      final r = await CrashForensicsService.checkPreviousExit();
      expect(r, isNull);
    });

    test('The suppress list will be passed to the native along with the channel parameters (otherwise "deleted without replacement" is empty talk)', () async {
      await CrashForensicsService.checkPreviousExit(
        suppress: const ['exit_1_4.txt', 'exit_2_4.txt'],
      );
      expect(nativeCalls.single.arguments, ['exit_1_4.txt', 'exit_2_4.txt']);
    });

    test('No parameters are passed when suppress is empty (maintaining the old behavior, one less serialization)', () async {
      await CrashForensicsService.checkPreviousExit();
      expect(nativeCalls.single.arguments, isNull);
    });
  });

  /// Criteria for "whether to prompt the user".
  ///
  /// Background (2026-09-25 user test): The old criterion is `CrashForensicsResult.newReports > 0`
  /// (several copies were added to the public directory this time), and clearing the cache will
  /// delete `crash/` ⇒ The same report is re-exported every time it is started, and is judged as
  /// "new" ⇒ **Infinitely repeated prompts**. Moreover, the old criterion treats Dart layer
  /// non-fatal errors (`dart_error_*`) as "abnormal exits", which is a false positive.
  group('Prompt criteria for abnormal exit report', () {
    test('Only exit_* / java_crash_* counts as "abnormal exit", dart_error_* does not', () {
      expect(CrashForensicsService.isExitReportName('exit_1700000000000_4.txt'), isTrue);
      expect(CrashForensicsService.isExitReportName('java_crash_1700000000001.txt'), isTrue);
      expect(CrashForensicsService.isExitReportName('dart_error_1700000000002.txt'), isFalse,
          reason: 'Uncaught errors in the Dart layer usually do not kill the process. When the "Exit abnormally" prompt appears, it is a false positive.');
      expect(CrashForensicsService.isExitReportName('unsupported_sdk29.txt'), isFalse);
    });

    test('selectUnnotified: Remove duplicates by file name (no prompt will be given if the report is re-exported after being deleted)', () {
      const current = ['exit_1_4.txt', 'exit_2_4.txt'];
      expect(CrashForensicsService.selectUnnotified(current, const []), current);
      expect(
        CrashForensicsService.selectUnnotified(current, const ['exit_1_4.txt']),
        ['exit_2_4.txt'],
      );
      expect(CrashForensicsService.selectUnnotified(current, current), isEmpty,
          reason: 'The same report cannot be prompted a second time');
      expect(CrashForensicsService.selectUnnotified(const [], current), isEmpty);
    });

    test('listExitReports: only list exit class reports in ascending order', () {
      final tmp = Directory.systemTemp.createTempSync('zf_crash_list_');
      CrashForensicsService.publicDirOverride = tmp.path;
      try {
        for (final name in [
          'exit_20_4.txt',
          'exit_10_6.txt',
          'java_crash_30.txt',
          'dart_error_99.txt', // Non-fatal error: Export retained, but does not count as "abnormal exit"
          'unsupported_sdk29.txt',
        ]) {
          File(p.join(tmp.path, name)).writeAsStringSync('x');
        }
        expect(CrashForensicsService.listExitReports(), [
          'exit_10_6.txt',
          'exit_20_4.txt',
          'java_crash_30.txt',
        ]);
      } finally {
        CrashForensicsService.publicDirOverride = null;
        tmp.deleteSync(recursive: true);
      }
    });

    test('listExitReports: Returns empty without throwing when the directory does not exist or the path is illegal.', () {
      CrashForensicsService.publicDirOverride = p.join(
        Directory.systemTemp.createTempSync('zf_crash_missing_').path,
        'not-exists',
      );
      expect(CrashForensicsService.listExitReports(), isEmpty);

      final blocker = File(
        p.join(Directory.systemTemp.createTempSync('zf_crash_blk_').path, 'file'),
      )..writeAsStringSync('x');
      CrashForensicsService.publicDirOverride = blocker.path; // Point to a file rather than a directory
      expect(() => CrashForensicsService.listExitReports(), returnsNormally);
      expect(CrashForensicsService.listExitReports(), isEmpty);
    });
  });

  /// Delivery ledger - "Reports deleted by users should not be added back."
  ///
  /// Background (2026-09-28 user test): Private archives are authoritative, and public directories
  /// are just **mirrors**, so after the user clears `Z3nF113/crash/`, the old reports will be
  /// restored intact next time they are started, which looks like "a bunch of crashes again."
  /// Criterion = Ledger (name that has been delivered) − Public directory status = Deleted by the
  /// user ⇒ Tell the native not to make it up again.
  group('Delivery ledger: Do not add back what is deleted by the user.', () {
    test('selectSuppressed: handed over, not here now ⇒ determined to be deleted by the user', () {
      const delivered = ['exit_1_4.txt', 'exit_2_4.txt', 'java_crash_3.txt'];
      expect(
        CrashForensicsService.selectSuppressed(delivered, {
          'exit_1_4.txt',
          'java_crash_3.txt',
        }),
        ['exit_2_4.txt'],
      );
      expect(
        CrashForensicsService.selectSuppressed(delivered, delivered.toSet()),
        isEmpty,
        reason: 'None deleted ⇒ Not suppressed (normal copy path is not affected)',
      );
      expect(
        CrashForensicsService.selectSuppressed(const [], const {}),
        isEmpty,
        reason: 'The ledger is empty when running for the first time ⇒ Nothing can be suppressed, otherwise the new user will never get the report',
      );
      expect(
        CrashForensicsService.selectSuppressed(delivered, const {}),
        delivered,
        reason: 'The public directory is completely cleared ⇒ It is regarded as all users being deleted and will not be replaced again.',
      );
    });

    test('selectSuppressed: The return value has been sorted (only the channel parameters are stable)', () {
      expect(
        CrashForensicsService.selectSuppressed([
          'b_2.txt',
          'a_1.txt',
          'c_3.txt',
        ], const {}),
        ['a_1.txt', 'b_2.txt', 'c_3.txt'],
      );
    });

    test('mergeLedger: union deduplication + ascending order', () {
      expect(
        CrashForensicsService.mergeLedger(
          ['exit_2_4.txt', 'exit_1_4.txt'],
          ['exit_2_4.txt', 'dart_error_3.txt'],
        ),
        ['dart_error_3.txt', 'exit_1_4.txt', 'exit_2_4.txt'],
      );
    });

    test('mergeLedger: Discard the oldest file based on file name timestamp when the upper limit is exceeded (the ledger cannot be infinitely long)', () {
      final delivered = [for (var i = 1; i <= 5; i++) 'exit_${1000 + i}_4.txt'];
      expect(
        CrashForensicsService.mergeLedger(delivered, const [], maxLedger: 3),
        ['exit_1003_4.txt', 'exit_1004_4.txt', 'exit_1005_4.txt'],
        reason: 'Only the most recent 3 entries are retained, and the oldest two are discarded.',
      );
    });

    test('mergeLedger: No one will be lost until the upper limit is exceeded (including the new report just delivered)', () {
      expect(
        CrashForensicsService.mergeLedger(
          const ['exit_1_4.txt'],
          const ['exit_1_4.txt', 'exit_2_4.txt'],
        ),
        ['exit_1_4.txt', 'exit_2_4.txt'],
      );
    });

    test('The timestamp is taken from the first number in the file name (the reason code cannot be spelled in)', () {
      // If the reason code is also spelled in, `_10` will become a 15-digit number, arranged after the 14-digit number.
      // So the "older report" is judged as "newer" - the sorting is wrong again.
      expect(
        CrashForensicsService.mergeLedger(
          const ['exit_1700000000000_10.txt', 'exit_1799999999999_5.txt'],
          const [],
          maxLedger: 1,
        ),
        ['exit_1799999999999_5.txt'],
        reason: 'The 1700000000000 one (older) should be lost instead of the 1799999999999',
      );
    });

    test('listAllReports: List all.txt (including dart_error_*), in ascending order', () {
      final tmp = Directory.systemTemp.createTempSync('zf_crash_all_');
      CrashForensicsService.publicDirOverride = tmp.path;
      try {
        for (final name in [
          'exit_20_4.txt',
          'dart_error_99.txt',
          'java_crash_30.txt',
          'unsupported_sdk29.txt',
          'not-a-report.log', // The native image will not be copied, and it should not be entered into the ledger.
        ]) {
          File(p.join(tmp.path, name)).writeAsStringSync('x');
        }
        expect(CrashForensicsService.listAllReports(), [
          'dart_error_99.txt',
          'exit_20_4.txt',
          'java_crash_30.txt',
          'unsupported_sdk29.txt',
        ], reason: 'The ledger must cover all the files that will be copied by the image. If one category is missed, the suppression will be missed.');
      } finally {
        CrashForensicsService.publicDirOverride = null;
        tmp.deleteSync(recursive: true);
      }
    });

    test('listAllReports: Returns empty without throwing when the directory does not exist or the path is illegal.', () {
      CrashForensicsService.publicDirOverride = p.join(
        Directory.systemTemp.createTempSync('zf_crash_all2_').path,
        'not-exists',
      );
      expect(CrashForensicsService.listAllReports(), isEmpty);

      final blocker = File(
        p.join(Directory.systemTemp.createTempSync('zf_crash_all3_').path, 'f'),
      )..writeAsStringSync('x');
      CrashForensicsService.publicDirOverride = blocker.path; // Point to a file rather than a directory
      expect(() => CrashForensicsService.listAllReports(), returnsNormally);
      expect(CrashForensicsService.listAllReports(), isEmpty);
    });
  });

  /// Bug signature - "the same bug triggered repeatedly" should be merged, "two different bugs"
  /// cannot be merged.
  group('signatureOf', () {
    test('The same bug is triggered repeatedly → the signature must be the same verbatim (to be merged through throttling)', () {
      final stack = StackTrace.fromString('#0 A\n#1 B\n#2 C');
      expect(
        CrashForensicsService.signatureOf('FlutterError', 'null check', stack),
        CrashForensicsService.signatureOf('FlutterError', 'null check', stack),
      );
    });

    test('The error text is different → the signature is different (two bugs cannot be merged into one)', () {
      final stack = StackTrace.fromString('#0 A');
      expect(
        CrashForensicsService.signatureOf('FlutterError', 'e1', stack),
        isNot(CrashForensicsService.signatureOf('FlutterError', 'e2', stack)),
      );
    });

    test('Different stack positions → different signatures (same kind but different landing points)', () {
      expect(
        CrashForensicsService.signatureOf(
            'FlutterError', 'e', StackTrace.fromString('#0 A\n#1 B')),
        isNot(CrashForensicsService.signatureOf(
            'FlutterError', 'e', StackTrace.fromString('#0 A\n#1 Z'))),
      );
    });

    test('No throwing when there is no stack (`recordError(..., null)` is the real calling method)', () {
      expect(
        () => CrashForensicsService.signatureOf('zone', 'e', null),
        returnsNormally,
      );
    });
  });

  /// Noise reduction gate - prevent the same error from overwhelming the report directory
  /// (synchronous disk writing will stall the UI thread).
  group('CrashErrorThrottle.admit', () {
    test('Only the first copy within the window is released, and the rest are suppressed; after the window is passed, the number of suppressions is released and the number of suppressions is displayed', () {
      final t = CrashErrorThrottle(
        sameSignatureWindow: const Duration(minutes: 5),
      );
      final t0 = DateTime(2026, 9, 25, 15, 58);
      expect(t.admit('sig', t0), 0, reason: 'The first batch must be released');

      for (var i = 1; i <= 11; i++) {
        expect(
          t.admit('sig', t0.add(Duration(seconds: i * 10))),
          isNull,
          reason: 'The $i-th repetition within the window should be suppressed (this is how the 12 copies were measured)',
        );
      }

      expect(
        t.admit('sig', t0.add(const Duration(minutes: 5))),
        11,
        reason: '"Reducing noise without losing information": the number of suppressions must be enough to be included in the next report',
      );
      // After release, the window restarts and the suppression count returns to zero.
      expect(t.admit('sig', t0.add(const Duration(minutes: 5, seconds: 1))), isNull);
    });

    test('Different signatures do not affect each other (one bug cannot suppress another)', () {
      final t = CrashErrorThrottle();
      final t0 = DateTime(2026, 9, 25);
      expect(t.admit('a', t0), 0);
      expect(t.admit('b', t0), 0);
      expect(t.admit('a', t0.add(const Duration(seconds: 1))), isNull);
      expect(t.admit('b', t0.add(const Duration(seconds: 1))), isNull);
    });
  });

  /// Total cropping - the last insurance for unlimited catalog expansion.
  group('CrashErrorThrottle.trim', () {
    test('If the upper limit is exceeded, only the oldest dart_error_* will be deleted, and other files in exit_*/java_crash_*/ will never be touched.', () {
      final dir = Directory.systemTemp.createTempSync('zf_crash_trim_');
      try {
        for (var i = 1; i <= 50; i++) {
          File(p.join(dir.path, 'dart_error_${1000 + i}.txt'))
              .writeAsStringSync('x');
        }
        for (final keep in [
          'exit_1_4.txt',
          'java_crash_1.txt',
          'user_note.txt',
          'unsupported_sdk29.txt',
        ]) {
          File(p.join(dir.path, keep)).writeAsStringSync('keep me');
        }

        final t = CrashErrorThrottle(maxReports: 40, keepReports: 20);
        expect(t.trim(dir.path), 30);

        final left = dir.listSync().map((e) => p.basename(e.path)).toList();
        final dartLeft =
            left.where((n) => n.startsWith('dart_error_')).toList()..sort();
        expect(dartLeft, hasLength(20));
        expect(dartLeft.first, 'dart_error_1031.txt',
            reason: 'Delete the oldest and keep the latest according to file name timestamp');
        expect(dartLeft.last, 'dart_error_1050.txt');

        for (final keep in [
          'exit_1_4.txt',
          'java_crash_1.txt',
          'user_note.txt',
          'unsupported_sdk29.txt',
        ]) {
          expect(left, contains(keep), reason: '$keep are authoritative evidence/user files and must not be cut');
        }
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('No files will be moved when the number of copies does not exceed the upper limit.', () {
      final dir = Directory.systemTemp.createTempSync('zf_crash_trim2_');
      try {
        for (var i = 1; i <= 5; i++) {
          File(p.join(dir.path, 'dart_error_$i.txt')).writeAsStringSync('x');
        }
        final t = CrashErrorThrottle(maxReports: 40, keepReports: 20);
        expect(t.trim(dir.path), 0);
        expect(dir.listSync(), hasLength(5));
      } finally {
        dir.deleteSync(recursive: true);
      }
    });

    test('If the directory does not exist/the path is illegal, 0 will be returned without throwing.', () {
      final t = CrashErrorThrottle();
      expect(
        t.trim(p.join(Directory.systemTemp.path, 'zf_no_such_dir_xyz')),
        0,
      );
      // Point to "file" instead of directory
      final blocker = File(
        p.join(Directory.systemTemp.createTempSync('zf_crash_trim3_').path, 'f'),
      )..writeAsStringSync('x');
      expect(() => t.trim(blocker.path), returnsNormally);
      expect(t.trim(blocker.path), 0);
    });
  });
}
