import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// SSH Host Key TOFU (Trust On First Use) Storage.
///
/// Previously, the two SFTP channels of Z3nF113 did not verify the host key:
/// - Native JSch channel: `StrictHostKeyChecking=no`;
/// - dartssh2 fallback channel: `onVerifyHostKey` not set (auto-accepted).
/// Both are completely open to man-in-the-middle attacks (MITM).
///
/// This warehouse implements accept-new semantics: the first connection records the fingerprint and
/// trusts it; if the fingerprint is consistent thereafter, it will be allowed; if it is
/// inconsistent (the server is reinstalled/hijacked), it will be rejected. The fingerprint is
/// stored in FlutterSecureStorage with the key `sftp_hostkey_<host>_<port>`.
abstract class SshHostKeyStore {
  static const FlutterSecureStorage _secure = FlutterSecureStorage();

  /// Test injection point: replace secure storage when non-null (always null in production
  /// environment).
  @visibleForTesting
  static Map<String, String>? overrideStore;

  static String _key(String host, int port) => 'sftp_hostkey_${host}_$port';

  static Future<String?> _read(String key) async {
    final store = overrideStore;
    if (store != null) return store[key];
    try {
      return await _secure.read(key: key);
    } catch (_) {
      // When secure storage is unavailable, the user cannot be completely locked out and is treated as "no record"
      return null;
    }
  }

  static Future<void> _write(String key, String value) async {
    final store = overrideStore;
    if (store != null) {
      store[key] = value;
      return;
    }
    try {
      await _secure.write(key: key, value: value);
    } catch (_) {}
  }

  /// TOFU Check: Return true to accept the host key.
  ///
  /// [fingerprint] is the `SHA256:<base64(no padding)>` format fingerprint (consistent with
  /// OpenSSH), which can be given directly by the callback of dartssh2, or calculated from the
  /// public key blob using [sha256Fingerprint].
  static Future<bool> verifyTofu({
    required String host,
    required int port,
    required String keyType,
    required String fingerprint,
  }) async {
    final key = _key(host, port);
    final stored = await _read(key);
    if (stored == null || stored.isEmpty) {
      await _write(key, '$keyType $fingerprint');
      return true;
    }
    return stored == '$keyType $fingerprint';
  }

  /// Computes a `SHA256:<base64>` fingerprint consistent with OpenSSH `ssh-keygen -lf` (base64
  /// without padding).
  static String sha256Fingerprint(List<int> blob) {
    final digest = crypto.sha256.convert(blob).bytes;
    return 'SHA256:${base64.encode(digest).replaceAll('=', '')}';
  }
}
