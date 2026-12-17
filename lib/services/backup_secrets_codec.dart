import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:pinenacl/api.dart';
import 'package:pinenacl/src/authenticated_encryption/secret.dart';

import 'crypt/scrypt.dart';

/// Global backup of "Sensitive Information Encryption Block" codec
///
/// Design (2026-10-03 Option A, user decision): Back up all sensitive credentials in JSON (remote
/// connection password, encrypted mount point/file password, safe/remote guard access hash,
/// ftp/web_share password, OAuth token, etc.) into a `secrets` encryption block, encrypted with
/// **user-entered backup password**; JSON only has salt value / nonce / in plain text Cipher text,
/// without revealing any credentials in plain text.
///
/// - KDF: scrypt(N=16384, r=8, p=1, keyLen=32) - the same implementation as the encryption module
/// (`crypt/scrypt.dart`), memory is difficult, and the cost of offline blasting of weak passwords is high.
/// - AEAD: XSalsa20-Poly1305 (NACL SecretBox, the same infrastructure as rclone crypt).
/// - The password is not written to disk or stored in any storage: if lost, only sensitive items can be reset (non-sensitive settings are not affected).
class BackupSecretsCodec {
  BackupSecretsCodec._();

  /// Encrypted block format identifier (used by the recovery side to identify v2 backups)
  static const String scheme = 'zf-backup-secrets-v1';

  static const int _saltLen = 16;
  static const int _nonceLen = 24;
  static const int _keyLen = 32;

  /// Generate random bytes (used once for backup/restore, small amount, Random.secure is enough)
  static Uint8List _randomBytes(int len) {
    final random = Random.secure();
    return Uint8List.fromList(
      List<int>.generate(len, (_) => random.nextInt(256)),
    );
  }

  static String _b64(List<int> bytes) => base64Encode(bytes);
  static Uint8List _unb64(String s) => base64Decode(s);

  /// Encrypt sensitive information payload into `secrets` blocks writable into JSON.
  ///
  /// The [payload] structure is found in [SettingsBackupService]
  /// (prefs/connection_credentials/mount_passwords/crypt_profiles/crypt_profile_bindings).
  static Future<Map<String, dynamic>> encrypt(
    Map<String, dynamic> payload,
    String passphrase,
  ) async {
    final salt = _randomBytes(_saltLen);
    final nonce = _randomBytes(_nonceLen);
    final plain = utf8.encode(jsonEncode(payload));

    // scrypt occupies 16MB of memory + tens of milliseconds. Put isolate to avoid stuck UI (same policy as safe).
    final key = await Isolate.run(() {
      return scrypt(
        utf8.encode(passphrase),
        salt,
        N: 16384,
        r: 8,
        p: 1,
        keyLength: _keyLen,
      );
    });

    final box = SecretBox(key);
    // pinenacl returns nonce(24) + ciphertext + tag(16); the nonce has been stored separately, peeled off
    final sealed = box.encrypt(plain, nonce: nonce);
    final cipherPlusTag = Uint8List.fromList(sealed.sublist(_nonceLen));

    return <String, dynamic>{
      'scheme': scheme,
      'kdf': 'scrypt',
      'n': 16384,
      'r': 8,
      'p': 1,
      'salt': _b64(salt),
      'nonce': _b64(nonce),
      'ciphertext': _b64(cipherPlusTag),
    };
  }

  /// Decrypt the `secrets` block, returning a payload of sensitive information.
  ///
  /// [BackupPassphraseException] is thrown when the password is incorrect/the block is damaged
  /// (Poly1305 verification fails), [FormatException] is thrown when the format is illegal.
  static Future<Map<String, dynamic>> decrypt(
    Map<String, dynamic> secretsBlock,
    String passphrase,
  ) async {
    final schemeTag = secretsBlock['scheme'];
    if (schemeTag != scheme) {
      throw const FormatException('Unsupported backup secrets scheme');
    }
    final salt = _unb64(secretsBlock['salt'] as String);
    final nonce = _unb64(secretsBlock['nonce'] as String);
    final cipher = _unb64(secretsBlock['ciphertext'] as String);
    final n = secretsBlock['n'] as int? ?? 16384;
    final r = secretsBlock['r'] as int? ?? 8;
    final p = secretsBlock['p'] as int? ?? 1;

    final key = await Isolate.run(() {
      return scrypt(
        utf8.encode(passphrase),
        salt,
        N: n,
        r: r,
        p: p,
        keyLength: _keyLen,
      );
    });

    final box = SecretBox(key);
    try {
      final plain = box.decrypt(ByteList(cipher), nonce: nonce);
      final decoded = jsonDecode(utf8.decode(plain));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid secrets payload');
      }
      return decoded;
    } catch (e) {
      // Poly1305 verification failure = incorrect password (or ciphertext is damaged), throw the password error message
      if (e is BackupPassphraseException || e is FormatException) rethrow;
      throw BackupPassphraseException();
    }
  }
}

/// Incorrect backup password (decryption verification failed)
class BackupPassphraseException implements Exception {
  const BackupPassphraseException();
  @override
  String toString() => 'BackupPassphraseException: wrong passphrase';
}
