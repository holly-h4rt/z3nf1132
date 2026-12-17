import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'package:z3nf113/services/debug_log_service.dart';
import 'package:z3nf113/ui/screens/debug_log_screen.dart';

void main() {
  const MethodChannel channel = MethodChannel('com.n1g31.z3nf113/debug_logcat');
  final DebugLogService service = DebugLogService.instance;

  setUp(() {
    service.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall call) async {
          return <String, Object?>{
            'ok': true,
            'lines': <String>[
              '12-10 23:56:01.000  123  456 I flutter : hello logcat',
            ],
            'error': '',
            'pid': 123,
          };
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  testWidgets('shows captured app logs and logcat lines', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      service.addAppLine('hello app');
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: const DebugLogScreen(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.textContaining('hello app'), findsOneWidget);
      expect(find.textContaining('App ('), findsOneWidget);

      await tester.tap(find.textContaining('Logcat ('));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      expect(find.textContaining('hello logcat'), findsOneWidget);

      // Dispose the route so its periodic refresh timers are cancelled.
      await tester.pumpWidget(const SizedBox());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
