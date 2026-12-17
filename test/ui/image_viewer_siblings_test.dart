// Regression test: open the image directly from the "browse page" (the caller **does not pass** siblingPaths / siblingItems)
// Three conditions must be met - this is the degradation point of v3.5.0 ~ v3.5.4:
// 1. The first frame is rendered immediately (`_imageList` cannot be empty ⇒ itemCount cannot be 0, otherwise the user will see blank);
// 2. After the directory scan is completed, the complete sibling list is obtained (the old version throws the error due to the isolate closure capture `this`
// `Illegal argument in isolate message` and is swallowed by `catch (_)` ⇒ always "1 of 1");
// 3. After getting the list, the current page should fall on the correct one, and it can be switched by sliding left or right.
//
// Non-picture files (.mp4 /.txt) in the same directory are not allowed to enter the list.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:photo_view/photo_view_gallery.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'package:z3nf113/ui/screens/image_viewer_screen.dart';

/// The legal PNG of 1x1 - must be able to be truly decoded, otherwise the decoding failure of
/// `Image` will go to `FlutterError.onError` and the test will be judged to fail directly (the
/// production code does not have an errorBuilder).
final Uint8List _kPng1x1 = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

/// Wait for the background directory scanning to be implemented.
///
/// The scan is run in the real isolate, and the return packet depends on the **real event loop**
/// delivery (`pump(Duration)` only advances the fake clock); and the continuation of `await` in
/// `_findSiblings` falls in the microtask queue of the fake zone (can only be flushed by `pump()`)
/// - so the two must be carried out alternately.
Future<void> _settleIsolateScan(
  WidgetTester tester,
  Finder target, {
  int maxSpins = 60,
}) async {
  var spins = 0;
  while (spins < maxSpins && target.evaluate().isEmpty) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    spins++;
  }
  await tester.pumpAndSettle();
  expect(spins, lessThan(maxSpins), reason: 'Directory scanning has not been implemented for a long time: $target never appears.');
}

void main() {
  late Directory dir;
  late List<String> imagePaths;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('zf_iv_siblings_');
    imagePaths = <String>[];
    for (var i = 0; i < 42; i++) {
      final path = p.join(dir.path, 'img_${i.toString().padLeft(2, '0')}.png');
      File(path).writeAsBytesSync(_kPng1x1);
      imagePaths.add(path);
    }
    // Non-image files in the same directory: Verify filtering and verify that the file header is no longer read for each non-image file.
    File(p.join(dir.path, 'clip.mp4')).writeAsBytesSync(List<int>.filled(64, 0));
    File(p.join(dir.path, 'notes.txt')).writeAsStringSync('hello');
  });

  tearDown(() {
    // The image decoder/file handle may still hold the file (deleteSync will report errno 32 under Windows),
    // This is a temporary directory. If it cannot be deleted, it will not affect the assertion. Just ignore it.
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  Widget wrap(String path) => MaterialApp(
    localizationsDelegates: L10n.localizationsDelegates,
    home: ImageViewerScreen(imagePath: path),
  );

  testWidgets('No siblingPaths: Render the first frame → scan to 42 pictures → locate the current page → slide left and right', (tester) async {
    await tester.pumpWidget(wrap(imagePaths[7]));

    // 1. The first frame occupancy: immediately "1 of 1", not the blank itemCount=0
    expect(
      find.text('1 of 1'),
      findsOneWidget,
      reason: 'The first frame must have content space (the old version of _imageList is empty ⇒ blank and wait for several seconds)',
    );
    expect(find.byType(PhotoViewGallery), findsOneWidget);

    // 2. After scanning is completed: total number 42 (.mp4 /.txt filtered), current page is the 8th picture
    await _settleIsolateScan(tester, find.text('8 of 42'));
    expect(
      find.text('8 of 42'),
      findsOneWidget,
      reason: 'The appearance of "1 of 1" means that the isolate parameter was thrown incorrectly and was swallowed up;'
          '"1 of 42" means the page jump did not wait for the new list to rebuild',
    );

    // 3. Swipe left or right
    await tester.fling(
      find.byType(PhotoViewGallery),
      const Offset(-300, 0),
      900,
    );
    await tester.pumpAndSettle();
    expect(find.text('9 of 42'), findsOneWidget, reason: 'Swipe left to switch to the next picture');

    await tester.fling(
      find.byType(PhotoViewGallery),
      const Offset(300, 0),
      900,
    );
    await tester.pumpAndSettle();
    expect(find.text('8 of 42'), findsOneWidget, reason: 'Swiping right should return to the previous picture');
  });

  testWidgets('When passing in siblingPaths, use the given list directly (both the count and the current page are correct)', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        home: ImageViewerScreen(
          imagePath: imagePaths[7],
          siblingPaths: imagePaths,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('8 of 42'), findsOneWidget);
    expect(find.text('img_07.png'), findsOneWidget, reason: 'The title takes the current image file name');
  });

  testWidgets('Mixed path separators (Windows / with \\) also target the current page instead of 1 of N', (tester) async {
    final mixed = imagePaths[7].replaceAll(r'\', '/');
    expect(mixed, isNot(imagePaths[7]), reason: 'Mixed use is only possible under Windows');

    await tester.pumpWidget(wrap(mixed));
    await _settleIsolateScan(tester, find.text('8 of 42'));
    expect(find.text('8 of 42'), findsOneWidget);
  });

  testWidgets('When there are only non-picture files in the directory, no error will be reported and it will be reduced to a single file.', (tester) async {
    final lone = Directory.systemTemp.createTempSync('zf_iv_lone_');
    addTearDown(() {
      try {
        if (lone.existsSync()) lone.deleteSync(recursive: true);
      } catch (_) {}
    });
    final only = p.join(lone.path, 'a.png');
    File(only).writeAsBytesSync(_kPng1x1);
    File(p.join(lone.path, 'a.mp4')).writeAsBytesSync(List<int>.filled(64, 0));

    await tester.pumpWidget(wrap(only));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 800)),
    );
    await tester.pumpAndSettle();
    expect(find.text('1 of 1'), findsOneWidget);
  });
}
