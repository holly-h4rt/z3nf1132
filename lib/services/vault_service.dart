import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'package:crypto/crypto.dart' as crypto;
import 'package:shared_preferences/shared_preferences.dart';

import 'crypt/scrypt.dart';

/// An encrypted entry in the vault (a UI-only model; it is no longer persisted).
///
/// The ciphertext is stored by rclone crypt in the `vault_crypt/` sandbox.
/// [VaultCryptService] handles all encryption and decryption; this class is only
/// used for list rendering and passing paths when previewing or restoring files.
class VaultFileRecord {
  /// Stable identifier assembled from the sandbox entry's physical path, used
  /// for de-duplicating list entries and matching items for deletion.
  final String id;

  /// Decrypted file name.
  final String originalName;

  /// Original path before encryption (from the source mapping; if unavailable,
  /// this is a virtual path inside the sandbox).
  final String originalPath;

  /// Physical path of the ciphertext in the sandbox.
  final String scrambledPath;

  /// Decrypted file size.
  final int size;

  /// Last modification time of the ciphertext (ISO 8601), used in list details.
  final String lockedAt;

  /// Whether this entry is a directory.
  final bool isFolder;

  VaultFileRecord({
    required this.id,
    required this.originalName,
    required this.originalPath,
    required this.scrambledPath,
    required this.size,
    required this.lockedAt,
    this.isFolder = false,
  });
}

/// Vault unlock-gate service (unlock password / fingerprint credentials).
///
/// ## Responsibility boundary (important)
/// This service **only validates the password for entering the vault UI**; it
/// does not participate in encryption or decryption. Sandbox encryption and
/// in-place encryption always use the master password and salt from
/// "Encryption Settings"; see [VaultCryptService]. Changing the unlock password
/// is therefore an **instant operation** and does not re-encrypt or affect any
/// encrypted files.
///
/// ## Relationship to the remote guard PIN
/// [RemoteGuardService] reuses the credentials managed here (`isPinSet`,
/// `setPin`, `verifyPin`, and `changePin` all delegate to this service), so
/// "Change PIN" also changes the vault unlock password.
///
/// ## History
/// Older versions (V1/V2/V3) also used the unlock password as the file
/// encryption key, so changing it required re-encrypting each entry. That
/// format has been completely removed. The gate credentials retain the
/// `vault_salt` and `vault_password_hash` keys: legacy records use
/// `sha256(password + salt)` and can be unlocked transparently; after successful
/// verification they are automatically upgraded to `scrypt` (see
/// `vault_password_scheme`). New passwords always use scrypt to prevent rapid
/// brute-force attacks against 6-digit PINs.
class VaultService {
  static const String _kSalt = 'vault_salt';
  static const String _kHash = 'vault_password_hash';

  /// Legacy V2/V3 global verification-token key (used only to identify upgraded
  /// users; it is no longer used for verification).
  static const String _kLegacyV2PwCheck = 'vault_v2_pwcheck';

  static final Random _secureRandom = Random.secure();

  /// Whether vault unlock has succeeded during this process (in-memory state;
  /// **reset on restart**).
  ///
  /// This is a session gate requiring one verification before encryption-related
  /// operations. After each app restart, the first operation involving encrypted
  /// files (open, rename, copy, move, delete, paste, etc.) prompts for the vault
  /// password. Subsequent operations in the same session do not prompt again.
  ///
  /// ⚠️ Intentionally not persisted: persistence would defeat the requirement
  /// to verify once after restarting the app.
  static bool _sessionUnlocked = false;

  /// Whether the vault has been unlocked during the current process session.
  static bool get isSessionUnlocked => _sessionUnlocked;

  /// Mark the current session as unlocked (called after a successful vault unlock).
  static void markSessionUnlocked() => _sessionUnlocked = true;

  /// Reset the session unlock state (optional; e.g. when locking after the app
  /// enters the background or the screen locks).
  static void resetSessionUnlock() => _sessionUnlocked = false;

  /// Whether an unlock password has been set.
  static Future<bool> isPasswordSet() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.containsKey(_kHash);
  }

  /// Whether the user upgraded from an older version without resetting the
  /// unlock password.
  ///
  /// Older versions may have only a V2/V3 verification token and no gate
  /// credentials (starting in V2, the password was stored only under
  /// `vault_v2_*`). In this case, the user must be prompted to set a new unlock
  /// password. Since the gate and encryption are now fully decoupled, resetting
  /// the password **does not** affect any encrypted files.
  static Future<bool> needsUnlockPasswordReset() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.containsKey(_kHash)) return false;
    return prefs.containsKey(_kLegacyV2PwCheck);
  }

  /// Set the unlock password (initial setup or reset).
  static Future<void> setPassword(String password) async {
    final prefs = await SharedPreferences.getInstance();
    final salt = base64Encode(_randomBytes(16));
    final hash = await _scryptHash(password, salt);
    await prefs.setString(_kSalt, salt);
    await prefs.setString(_kHash, hash);
    await prefs.setString(_kScheme, _kSchemeScrypt);
  }

  /// Verify the unlock password.
  ///
  /// Legacy gate hashes use a single round of SHA-256 and can be brute-forced
  /// quickly. New passwords use scrypt (a memory-hard KDF). If an existing
  /// SHA-256 record is found and the password verifies, it is transparently
  /// upgraded to scrypt without the user's involvement.
  static Future<bool> verifyPassword(String password) async {
    final prefs = await SharedPreferences.getInstance();
    final salt = prefs.getString(_kSalt);
    final hash = prefs.getString(_kHash);
    if (salt == null || hash == null) return false;
    final scheme = prefs.getString(_kScheme) ?? _kSchemeLegacySha256;
    if (scheme == _kSchemeScrypt) {
      return hash == await _scryptHash(password, salt);
    }
    final legacyOk = hash == _legacyHash(password, salt);
    if (legacyOk) {
      // Silently upgrade the legacy SHA-256 record to scrypt.
      try {
        await setPassword(password);
      } catch (_) {
        // A failed upgrade does not affect the current unlock result.
      }
    }
    return legacyOk;
  }

  /// Change the unlock password.
  ///
  /// ⚠️ Unlike older versions, this **does not** re-encrypt any files. The old
  /// implementation re-encrypted every entry with the new password, causing
  /// large-file stalls and data loss if the password change failed. This now
  /// completes instantly with a single SharedPreferences write.
  ///
  /// Returns false if the old password fails verification.
  static Future<bool> changePassword(String oldPassword, String newPassword) async {
    if (!await verifyPassword(oldPassword)) return false;
    await setPassword(newPassword);
    return true;
  }

  /// Gate hash-scheme identifiers.
  static const String _kScheme = 'vault_password_scheme';
  static const String _kSchemeLegacySha256 = 'sha256';
  static const String _kSchemeScrypt = 'scrypt-v1';

  /// Legacy gate hash: sha256(password + salt).
  ///
  /// Used only to verify existing records (`vault_salt` /
  /// `vault_password_hash`); all new records use [_scryptHash].
  static String _legacyHash(String password, String salt) =>
      crypto.sha256.convert(utf8.encode(password + salt)).toString();

  /// scrypt gate hash (N=16384, r=8, p=1; memory-hard, preventing rapid
  /// brute-force attacks against 6-digit numeric PINs).
  ///
  /// Running scrypt on the main isolate would stall the UI (about 16 MB of
  /// memory and tens of milliseconds), so it runs in a separate isolate.
  static Future<String> _scryptHash(String password, String salt) async {
    return Isolate.run(() {
      final derived = scrypt(
        utf8.encode(password),
        utf8.encode(salt),
        N: 16384,
        r: 8,
        p: 1,
        keyLength: 32,
      );
      return base64Encode(derived);
    });
  }

  static List<int> _randomBytes(int n) =>
      List<int>.generate(n, (_) => _secureRandom.nextInt(256));
}
