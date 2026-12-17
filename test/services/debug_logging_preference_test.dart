import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:z3nf113/providers/file_manager_provider.dart';
import 'package:z3nf113/services/preferences_service.dart';
import 'package:z3nf113/services/webdav_debug_log.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('debug logging defaults off and persists the user choice', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await PreferencesService.init();

    expect(PreferencesService.getDebugLoggingEnabled(), isFalse);

    await PreferencesService.saveDebugLoggingEnabled(true);
    expect(PreferencesService.getDebugLoggingEnabled(), isTrue);

    await PreferencesService.saveDebugLoggingEnabled(false);
    expect(PreferencesService.getDebugLoggingEnabled(), isFalse);
  });

  test('provider switch drives WebdavDebugLog and persists', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await PreferencesService.init();
    final FileManagerProvider provider = FileManagerProvider();

    expect(provider.debugLoggingEnabled, isFalse);
    expect(WebdavDebugLog.enabled, isFalse);

    provider.setDebugLoggingEnabled(true);
    expect(provider.debugLoggingEnabled, isTrue);
    expect(WebdavDebugLog.enabled, isTrue);
    expect(PreferencesService.getDebugLoggingEnabled(), isTrue);

    provider.setDebugLoggingEnabled(false);
    expect(provider.debugLoggingEnabled, isFalse);
    expect(WebdavDebugLog.enabled, isFalse);
    expect(PreferencesService.getDebugLoggingEnabled(), isFalse);
  });
}
