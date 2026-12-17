import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'vault_service.dart';
import '../ui/screens/remote_guard_screen.dart';

/// Remote access protection service: Use PIN code to protect "Saved remote servers" and "Remote
/// content of category pages".
///
/// PIN Shares the same unlock password with the private safe (VaultService)**: the service's
/// isPinSet / setPin / verifyPin / changePin all delegate to VaultService.
/// Since safe access control and encryption have been completely decoupled, "modify PIN code" is an **instantaneous operation**,
/// No files will be re-encrypted.
/// - Protection switch remote_guard_enabled / start application protection remote_guard_app_lock are still independent
/// - Unlocked status: memory-level session flag. After the verification is passed, PIN will not be repeated again during this run;
/// Automatically relocks the app after restart (cold start protection).
class RemoteGuardService {
  RemoteGuardService._();

  static const _kEnabled = 'remote_guard_enabled';
  /// Activate the application protection switch (share the same set PIN with the remote guard)
  static const _kAppLock = 'remote_guard_app_lock';

  /// Standalone PIN key for older (v1.1.30 and earlier) remote guards for one-time migration
  static const _kLegacySalt = 'remote_guard_salt';
  static const _kLegacyHash = 'remote_guard_hash';
  static bool _migrateChecked = false;

  /// One-time migration: The old version of Remote Guard PIN and the safe use the same hashing
  /// scheme (sha256(pin+salt)), so directly moving the old hash to the safe key can retain the
  /// user's original PIN to avoid the remote guard being locked after the upgrade. Only executed if
  /// the safe has not yet been set with a password; if it has been set (the user has hidden files),
  /// the safe PIN will prevail.
  static Future<void> _migrateLegacyPinIfNeeded() async {
    if (_migrateChecked) return;
    _migrateChecked = true;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.containsKey('vault_password_hash')) return;
    final legacySalt = prefs.getString(_kLegacySalt);
    final legacyHash = prefs.getString(_kLegacyHash);
    if (legacySalt != null && legacyHash != null) {
      await prefs.setString('vault_salt', legacySalt);
      await prefs.setString('vault_password_hash', legacyHash);
      await prefs.remove(_kLegacySalt);
      await prefs.remove(_kLegacyHash);
    }
  }

  /// Session-level unlock flag (memory, not persistent: re-lock after restarting the app)
  static bool _unlocked = false;

  /// Enable session-level unlock flag for app protection (memory, not persistent: re-lock after app
  /// restart)
  static bool _appUnlocked = false;

  // ── PIN Management (entrusted to VaultService: shared with the private safe) ───────────────────

  /// Whether PIN has been set: equivalent to whether the safe password has been set
  static Future<bool> isPinSet() async {
    await _migrateLegacyPinIfNeeded();
    return VaultService.isPasswordSet();
  }

  /// Setting PIN: Equivalent to setting the safe password
  static Future<void> setPin(String pin) async => VaultService.setPassword(pin);

  /// Verify PIN: Equivalent to verifying the safe password
  static Future<bool> verifyPin(String pin) async {
    await _migrateLegacyPinIfNeeded();
    return VaultService.verifyPassword(pin);
  }

  /// Modify PIN: equivalent to modifying the safe unlock password (effective immediately and does
  /// not affect any encrypted files). Returning false indicates that the old password verification
  /// failed.
  static Future<bool> changePin(String oldPin, String newPin) async =>
      VaultService.changePassword(oldPin, newPin);

  // ── Protection switch ─────────────────────────────────────────────────────

  static Future<bool> isEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_kEnabled) ?? false;
  }

  static Future<void> setEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kEnabled, enabled);
    // Turning off protection is considered unlocking to avoid remaining locked states.
    if (!enabled) _unlocked = true;
  }

  // ── Session unlock status ────────────────────────────────────────────────────

  static bool get isUnlocked => _unlocked;

  static void unlock() => _unlocked = true;

  static void lock() => _unlocked = false;

  // ──Enable App Protection─────────────────────────────────────────────────────

  /// Enable application protection switch: After turning it on, you need to enter PIN to enter the
  /// application during cold start. Only allowed if PIN is set (UI layer guaranteed).
  static Future<bool> isAppLockEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_kAppLock) ?? false;
  }

  static Future<void> setAppLockEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAppLock, enabled);
  }

  /// Start protection session-level unlock flag (memory, not persistent: re-lock after restarting
  /// the app)
  static bool get isAppUnlocked => _appUnlocked;

  static void unlockApp() => _appUnlocked = true;

  // ──Visit the Guard─────────────────────────────────────────────────────

  /// Unified guard before entering remote content:
  /// - Protection is not enabled or this session has been unlocked → Directly release (true)
  /// - Otherwise, the PIN verification page will pop up. If the verification is passed, it will be unlocked and released; if canceled/failed, false will be returned.
  ///
  /// It is called in three places: drawer page connection item, network category page connection
  /// item, and media category page remote range switching.
  static Future<bool> guard(BuildContext context) async {
    if (!await isEnabled()) return true;
    if (_unlocked) return true;
    if (!context.mounted) return false;
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => const RemoteGuardScreen(mode: RemoteGuardMode.gate),
      ),
    );
    if (ok == true) {
      _unlocked = true;
      return true;
    }
    return false;
  }
}
