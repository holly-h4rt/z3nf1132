import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Password safekeeping for biometric unlocking.
///
/// The safe password is stored encrypted by Android Keystore (EncryptedSharedPreferences) / iOS
/// Keychain and is only read after [local_auth] biometric verification is passed. It is used to
/// automatically fill and unlock the safe, avoiding manual entry every time.
///
/// Note: What is stored here is the user-set safe password itself, not the master key. This value
/// is protected at the Keystore/Keychain hardware level even if the device is not set up for
/// biometrics; biometrics are only a second level of authentication before reading.
class VaultBiometricStore {
  static const String _kPassword = 'vault_biometric_password';

  static const FlutterSecureStorage _storage = FlutterSecureStorage();

  /// Save (called when fingerprint unlocking is enabled). Overwriting.
  static Future<void> save(String password) async {
    await _storage.write(key: _kPassword, value: password);
  }

  /// Read saved passwords. Returns null if not saved.
  static Future<String?> read() async {
    return _storage.read(key: _kPassword);
  }

  /// Clear (called when fingerprint unlocking is turned off).
  static Future<void> clear() async {
    await _storage.delete(key: _kPassword);
  }

  /// Whether credentials have been saved (used to determine whether to display the fingerprint
  /// unlock button).
  static Future<bool> hasCredential() async {
    final v = await _storage.read(key: _kPassword);
    return v != null && v.isNotEmpty;
  }

  // ── Preferred unlocking method (it will automatically pop up first when unlocking next time) ──────────────────────────────
  // Values: 'biometric' (fingerprint) / 'password' (password). Record safes and remote guards respectively,
  // Because the two entrances are independent, users may prefer different methods in different scenarios.

  static const String _kVaultMethod = 'vault_preferred_unlock';
  static const String _kGuardMethod = 'remote_guard_preferred_unlock';

  /// Save safe unlocking preferences.
  static Future<void> savePreferredUnlock(String method) async {
    await _storage.write(key: _kVaultMethod, value: method);
  }

  /// Reads the safe's preferred unlocking method; returns null if not set.
  static Future<String?> readPreferredUnlock() async {
    return _storage.read(key: _kVaultMethod);
  }

  /// Save remote guard/launch application protection preference unlocking method.
  static Future<void> saveGuardPreferredUnlock(String method) async {
    await _storage.write(key: _kGuardMethod, value: method);
  }

  /// Reads remote guard/launch application protection preference unlocking method; returns null if
  /// not set.
  static Future<String?> readGuardPreferredUnlock() async {
    return _storage.read(key: _kGuardMethod);
  }
}
