import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:z3nf113/main.dart';
import 'package:z3nf113/providers/file_manager_provider.dart';
import 'package:z3nf113/providers/media_provider.dart';

void main() {
  testWidgets('Z3nF113App initialization smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => FileManagerProvider()),
          ChangeNotifierProvider(create: (_) => MediaProvider()),
        ],
        child: const Z3nF113App(),
      ),
    );

    expect(find.byType(MaterialApp), findsOneWidget);
  });
}
