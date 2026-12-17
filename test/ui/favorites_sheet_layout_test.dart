import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Replicate the layout skeleton of `FavoritesSheet`, specifically nailing the constraint of "panel
/// height adapts to content".
///
/// The easiest pitfall here is to write `Flexible` in the list area as `Expanded`. The old version
/// has a drawer on the right side (the height of the parent is determined), so `Expanded` can be
/// used; after changing to the bottom panel, the height is determined by the content. `Expanded`
/// will directly throw an exception in a scroll column with unbounded height, and will also
/// override the adaptive behavior of "getting shorter after folding".
class _Harness extends StatelessWidget {
  const _Harness({required this.items});

  final int items;

  @override
  Widget build(BuildContext context) {
    final maxHeight = MediaQuery.of(context).size.height * 0.68;
    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      alignment: Alignment.bottomCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(width: 36, height: 4, color: Colors.black26),
            Container(key: const ValueKey('header'), height: 40, color: Colors.blue),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    for (var i = 0; i < items; i++)
                      Container(key: ValueKey('item$i'), height: 40, color: Colors.grey),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> _openSheet(
  WidgetTester tester,
  Widget Function(BuildContext context, StateSetter setState) onBuild,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (ctx) => Center(
            child: TextButton(
              onPressed: () => showModalBottomSheet<void>(
                context: ctx,
                isScrollControlled: true,
                builder: (_) => StatefulBuilder(builder: onBuild),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

double _screenHeight(WidgetTester tester) =>
    tester.view.physicalSize.height / tester.view.devicePixelRatio;

void main() {
  testWidgets('Less content: The panel is shortened according to the actual content and does not occupy the upper limit.', (tester) async {
    await _openSheet(tester, (ctx, setState) => const _Harness(items: 2));

    final height = tester.getSize(find.byType(_Harness)).height;
    // 4 (handles) + 40 (titles) + 2 × 40 (entries) = 124
    expect(height, closeTo(124, 1));
    expect(height, lessThan(_screenHeight(tester) * 0.68));
  });

  testWidgets('Lots of content: Capped at 68% of screen height, the rest is scrolled internally', (tester) async {
    await _openSheet(tester, (ctx, setState) => const _Harness(items: 50));

    final height = tester.getSize(find.byType(_Harness)).height;
    expect(height, closeTo(_screenHeight(tester) * 0.68, 1));
    final beforeY = tester.getTopLeft(find.byKey(const ValueKey('item49'))).dy;
    await tester.drag(find.byType(SingleChildScrollView), const Offset(0, -2000));
    await tester.pumpAndSettle();
    final afterY = tester.getTopLeft(find.byKey(const ValueKey('item49'))).dy;
    // Can really roll up = the part that exceeds the upper limit is returned to internal scrolling instead of being cut off
    expect(afterY, lessThan(beforeY));
  });

  testWidgets('After folding and stowing: the panel automatically shrinks (the core appeal of this transformation)', (tester) async {
    var items = 12;
    late StateSetter sheetSetState;
    await _openSheet(tester, (ctx, setState) {
      sheetSetState = setState;
      return _Harness(items: items);
    });

    final before = tester.getSize(find.byType(_Harness)).height;
    // 12×40 + 44 = 524 > upper limit, which has been capped at this time
    expect(before, closeTo(_screenHeight(tester) * 0.68, 1));

    // Trigger reconstruction: entries received from 12 to 2 (equivalent to a group being collapsed)
    sheetSetState(() => items = 2);
    await tester.pumpAndSettle();

    final after = tester.getSize(find.byType(_Harness)).height;
    expect(after, closeTo(124, 1));
    expect(after, lessThan(before));
  });
}
