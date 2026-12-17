import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'package:z3nf113/ui/screens/image_editor_screen.dart';

Future<Uint8List> makePng() async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, 320, 240),
    Paint()..color = const Color(0xFFFF0000),
  );
  final img = await recorder.endRecording().toImage(320, 240);
  final data = await img.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

Widget wrap(Widget child) => MaterialApp(
  localizationsDelegates: const [
    GlobalMaterialLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
    L10n.delegate,
  ],
  supportedLocales: L10n.supportedLocales,
  locale: const Locale('en'),
  home: child,
);

final _painterFinder = find.byWidgetPredicate(
  (w) =>
      w is CustomPaint &&
      w.painter != null &&
      w.painter!.runtimeType.toString() == '_DrawPreviewPainter',
);

dynamic get painter => (_painterFinder.evaluate().single.widget as CustomPaint)
    .painter as dynamic;

Rect displayRect() => painter.displayRect as Rect;

List<Map<dynamic, dynamic>> get strokes =>
    (painter.strokes as List).cast<Map<dynamic, dynamic>>();

Offset toGlobal(Offset local) {
  final box = _painterFinder.evaluate().single.renderObject! as RenderBox;
  return box.localToGlobal(local);
}

/// Normalized point → global coordinates (based on painter's displayRect).
Offset normToGlobal(Offset n) {
  final d = displayRect();
  return toGlobal(Offset(d.left + n.dx * d.width, d.top + n.dy * d.height));
}

void main() {
  testWidgets('text box create, edit, commit, handle drag', (tester) async {
    await tester.runAsync(() async {
      final png = await makePng();
      final file = File(
        '${Directory.systemTemp.path}/editor_draw_test_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await file.writeAsBytes(png);

      await tester.pumpWidget(wrap(ImageEditorScreen(imagePath: file.path)));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Switch to the Drawing tab
      await tester.tap(find.text('Draw'));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Click on the Text Tool → Center Area Box
      await tester.tap(find.text('Text'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(strokes.length, 1, reason: 'The text tool should create 1 center area box object');
      expect(strokes[0]['tool'], 'text');

      // Click the center of the area box → input locally
      await tester.tapAt(normToGlobal(const Offset(0.5, 0.5)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(TextField), findsOneWidget);

      // Enter text
      await tester.enterText(find.byType(TextField), 'Hello');
      await tester.pump();

      // Click on the blank space outside the area box → Submit
      await tester.tapAt(normToGlobal(const Offset(0.05, 0.1)));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // ignore: avoid_print
      print('strokes after commit: $strokes');
      expect(
        strokes.isNotEmpty && strokes[0]['text'] == 'Hello',
        isTrue,
        reason: 'After submission the text should be written back to the object',
      );

      // Handle drag: Drag outward from the lower right corner → Zoom in
      final obj = strokes[0];
      final br = normToGlobal(
        Offset(
          ((obj['x'] as num) + (obj['w'] as num)).toDouble(),
          ((obj['y'] as num) + (obj['h'] as num)).toDouble(),
        ),
      );
      final g = await tester.startGesture(br);
      await tester.pump();
      await g.moveBy(const Offset(60, 30));
      await tester.pump();
      // ignore: avoid_print
      print('mid-drag objDraftRect: ${painter.objDraftRect}');
      await g.moveBy(const Offset(30, 20));
      await tester.pump();
      await g.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final obj2 = strokes[0];
      // ignore: avoid_print
      print('obj after handle drag: $obj2');
      expect(
        (obj2['w'] as num) > (obj['w'] as num) ||
            (obj2['h'] as num) > (obj['h'] as num),
        isTrue,
        reason: 'Dragging the handle outward should enlarge the area frame',
      );
    });
  });

  testWidgets('handle drag works while text editing (input box hidden)', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final png = await makePng();
      final file = File(
        '${Directory.systemTemp.path}/editor_draw_test3_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await file.writeAsBytes(png);

      await tester.pumpWidget(wrap(ImageEditorScreen(imagePath: file.path)));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.text('Draw'));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.text('Text'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      // Click the center of the area box → enter in-place input (hidden 1×1 TextField)
      await tester.tapAt(normToGlobal(const Offset(0.5, 0.5)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(TextField), findsOneWidget);

      // The real-time text in the input should be passed to the brush (drawn in the area box)
      await tester.enterText(find.byType(TextField), 'Hi');
      await tester.pump();
      expect(painter.editText, 'Hi', reason: 'Input Chinese characters should be drawn into the area box in real time');
      expect(painter.textEditIdx, greaterThan(-1));

      // During input, directly drag the handle in the lower right corner → the area will be enlarged without interrupting the input (the input box still exists)
      final before = Rect.fromLTWH(
        (strokes[0]['x'] as num).toDouble(),
        (strokes[0]['y'] as num).toDouble(),
        (strokes[0]['w'] as num).toDouble(),
        (strokes[0]['h'] as num).toDouble(),
      );
      final br = normToGlobal(before.bottomRight);
      final g = await tester.startGesture(br);
      await tester.pump();
      await g.moveBy(const Offset(80, 40));
      await tester.pump();
      await g.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byType(TextField), findsOneWidget, reason: 'Handle dragging should not interrupt input');
      final after = Rect.fromLTWH(
        (strokes[0]['x'] as num).toDouble(),
        (strokes[0]['y'] as num).toDouble(),
        (strokes[0]['w'] as num).toDouble(),
        (strokes[0]['h'] as num).toDouble(),
      );
      expect(
        after.width > before.width || after.height > before.height,
        isTrue,
        reason: 'Dragging the handle during input should enlarge the area box',
      );

      // Submit: the text is written back and the scaled size is retained
      await tester.tapAt(normToGlobal(const Offset(0.05, 0.1)));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 700));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(strokes[0]['text'], 'Hi', reason: 'After submission the text should be written back to the object');
      expect(
        (strokes[0]['h'] as num) > before.height,
        isTrue,
        reason: 'The height of the zoomed area box in the input should be retained after submission (the text is enlarged with the box)',
      );
    });
  });

  testWidgets('ellipse drag creates shape object', (tester) async {
    await tester.runAsync(() async {
      final png = await makePng();
      final file = File(
        '${Directory.systemTemp.path}/editor_draw_test4_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await file.writeAsBytes(png);

      await tester.pumpWidget(wrap(ImageEditorScreen(imagePath: file.path)));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.text('Draw'));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.text('Ellipse'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(strokes.isEmpty, isTrue);

      // The draft should be updated in real time during the dragging process (the brush draws an ellipse preview)
      final g = await tester.startGesture(normToGlobal(const Offset(0.2, 0.2)));
      await tester.pump();
      await g.moveBy(const Offset(150, 100));
      await tester.pump();
      expect(painter.draftStart, isNotNull, reason: 'There should be an ellipse draft in the drag');
      expect(
        (painter.draftEnd as Offset) != (painter.draftStart as Offset),
        isTrue,
        reason: 'The end point of the draft during dragging should follow the finger',
      );
      await g.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(strokes.length, 1, reason: 'Letting go should submit 1 ellipse object');
      expect(strokes[0]['tool'], 'ellipse');
      expect((strokes[0]['w'] as num) > 0, isTrue);
      expect((strokes[0]['h'] as num) > 0, isTrue);
    });
  });

  testWidgets('rect drag creates shape object', (tester) async {
    await tester.runAsync(() async {
      final png = await makePng();
      final file = File(
        '${Directory.systemTemp.path}/editor_draw_test2_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await file.writeAsBytes(png);

      await tester.pumpWidget(wrap(ImageEditorScreen(imagePath: file.path)));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.text('Draw'));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.text('Rectangle'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(strokes.isEmpty, isTrue, reason: 'Rectangle tool should not pre-build objects');

      // Drag from the upper left margin to the middle
      final g = await tester.startGesture(normToGlobal(const Offset(0.1, 0.1)));
      await tester.pump();
      await g.moveBy(
        normToGlobal(const Offset(0.5, 0.4)) -
            normToGlobal(const Offset(0.1, 0.1)),
      );
      await tester.pump();
      // ignore: avoid_print
      print(
        'mid-drag draft: ${painter.draftStart} -> ${painter.draftEnd}',
      );
      await tester.pump(const Duration(milliseconds: 50));
      await g.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // ignore: avoid_print
      print('strokes after rect drag: $strokes');
      expect(strokes.length, 1, reason: 'Drag should submit 1 rectangular object');
      expect(strokes[0]['tool'], 'rect');
      expect((strokes[0]['w'] as num) > 0, isTrue);
    });
  });
}
