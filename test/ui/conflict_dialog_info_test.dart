import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'package:z3nf113/l10n/generated/app_localizations_en.dart';
import 'package:z3nf113/ui/widgets/conflict_dialog.dart';

/// The rendering of the "File already exists" conflict dialog has returned (shared by local ↔
/// remote paste links).
///
/// Overwriting history defect: the remote file does not have a local path, and the old caller
/// passes `File('')` to both sides. Dart's `File('').stat()` **does not throw an exception**, but
/// returns `size: -1 / 1970-01-01`. After `formatBytes`, the dialog displays "0 B · 1970-01-01";
/// and when the old implementation stat throws an exception, `_statsLoaded` remains false → rotates
/// permanently (the user only sees a "dead" dialog).
///
/// Only **rendering** is covered here: see `test/ui/conflict_file_info_resolve_test.dart` for the
/// real file stat branch (the FakeAsync of the widget test does not drive `dart:io`, and the Future
/// of the real stat never completes).
Widget _host(Widget child) => MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(body: child),
    );

/// Advance the microtask and rebuild two frames (information parsing is async, the first frame is
/// still loading).
Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
}

void main() {
  const fileName = 'app-arm64-v8a-release.apk';

  testWidgets('remote sides + provide remote information → show true size/time, never 0 B/1970', (tester) async {
    await tester.pumpWidget(_host(ConflictDialog(
      fileName: fileName,
      sourceFile: File(''),
      destFile: File(''),
      sourceInfo: ConflictFileInfo(
        size: 2 * 1024 * 1024,
        modified: DateTime(2026, 9, 19, 23, 40),
      ),
      destInfo: ConflictFileInfo(
        size: 4 * 1024 * 1024,
        modified: DateTime(2026, 9, 18, 12, 0),
      ),
    )));
    await _settle(tester);

    expect(find.textContaining(fileName), findsOneWidget);
    expect(find.text('2.00 MB'), findsOneWidget, reason: 'Real size of new (remote source)');
    expect(find.text('4.00 MB'), findsOneWidget, reason: 'The actual size of the existing (remote target)');
    expect(find.textContaining('2026-09-19'), findsOneWidget);
    expect(find.textContaining('2026-09-18'), findsOneWidget);

    // Key regression: Placeholder values obtained by Dart on empty path stat (size=-1 → "0 B",
    // modified=epoch → 「1970-01-01」）
    expect(find.text('0 B'), findsNothing);
    expect(find.textContaining('1970'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('Unknown information (remote list not available mtime/size) → display — instead of 0 B / 1970', (tester) async {
    await tester.pumpWidget(_host(ConflictDialog(
      fileName: fileName,
      sourceFile: File(''),
      destFile: File(''),
      sourceInfo: const ConflictFileInfo(),
      destInfo: const ConflictFileInfo(),
    )));
    await _settle(tester);

    expect(find.text('—'), findsNWidgets(4), reason: 'The size and time of the two cards are displayed one each -');
    expect(find.textContaining('1970'), findsNothing);
    expect(find.text('0 B'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing,
        reason: 'Information parsing must end and cannot be left in a permanent circle');
  });

  testWidgets('When the modification time is unknown, "newer" will not be highlighted (no unknown values will be compared)', (tester) async {
    await tester.pumpWidget(_host(ConflictDialog(
      fileName: fileName,
      sourceFile: File(''),
      destFile: File(''),
      sourceInfo: const ConflictFileInfo(size: 100),
      destInfo: ConflictFileInfo(
        size: 200,
        modified: DateTime(2026, 9, 19, 23, 40),
      ),
    )));
    await _settle(tester);

    expect(find.text('100.00 B'), findsOneWidget, reason: 'size is known and will still be displayed as usual');
    expect(find.text(L10nEn().msg_newer), findsNothing);
  });

  testWidgets('The time on both sides is known and the source is newer → "Newer" only appears once on the "New File" card', (tester) async {
    await tester.pumpWidget(_host(ConflictDialog(
      fileName: fileName,
      sourceFile: File(''),
      destFile: File(''),
      sourceInfo: ConflictFileInfo(
        size: 100,
        modified: DateTime(2026, 9, 19, 23, 40),
      ),
      destInfo: ConflictFileInfo(
        size: 200,
        modified: DateTime(2026, 9, 18, 10, 0),
      ),
    )));
    await _settle(tester);

    expect(find.text(L10nEn().msg_newer), findsOneWidget);
  });

  testWidgets('The time on both sides is known and the target is newer → "newer" is marked on the side of the existing document (also only appears once)', (tester) async {
    await tester.pumpWidget(_host(ConflictDialog(
      fileName: fileName,
      sourceFile: File(''),
      destFile: File(''),
      sourceInfo: ConflictFileInfo(
        size: 100,
        modified: DateTime(2026, 9, 18, 10, 0),
      ),
      destInfo: ConflictFileInfo(
        size: 200,
        modified: DateTime(2026, 9, 19, 23, 40),
      ),
    )));
    await _settle(tester);

    expect(find.text(L10nEn().msg_newer), findsOneWidget);
  });
}
