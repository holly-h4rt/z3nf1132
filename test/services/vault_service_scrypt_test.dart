/// The safe unlocking password hashing scheme is back.
///
/// The old solution is a single round of sha256(password+salt), and the 6-digit number PIN can be exhausted in seconds.
/// The new scheme is scrypt(N=16384,r=8,p=1), and the existing sha256 is recorded when the first verification is passed.
/// Transparent upgrade** (no user awareness, no need to reset password). This test nails:
/// 1. Use scrypt to set a new password and it can be verified;
/// 2. Old sha256 records can be unlocked silently and automatically upgraded to scrypt;
/// 3. After the upgrade, the old hash is replaced and incorrect passwords are still rejected.
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:z3nf113/services/vault_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('The new password uses the scrypt scheme and can be verified', () async {
    SharedPreferences.setMockInitialValues({});
    await VaultService.setPassword('123456');
    expect(await VaultService.verifyPassword('123456'), isTrue);
    expect(await VaultService.verifyPassword('654321'), isFalse);
    expect(await VaultService.isPasswordSet(), isTrue);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('vault_password_scheme'), 'scrypt-v1');
    // scrypt output is 32 bytes base64
    final hash = prefs.getString('vault_password_hash')!;
    expect(base64.decode(hash).length, 32);
  });

  test('Old version sha256 records can be unlocked and automatically upgraded without any detection.', () async {
    final saltBytes = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      saltBytes[i] = i;
    }
    final salt = base64Encode(saltBytes);
    final legacyHash =
        crypto.sha256.convert(utf8.encode('pin123$salt')).toString();
    SharedPreferences.setMockInitialValues({
      'vault_salt': salt,
      'vault_password_hash': legacyHash,
      // No vault_password_scheme key → Treat as legacy sha256
    });

    // The old password passes without any problem (the user is not required to reset it)
    expect(await VaultService.verifyPassword('pin123'), isTrue);

    // Automatically upgraded to scrypt and old hashes replaced
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('vault_password_scheme'), 'scrypt-v1');
    expect(prefs.getString('vault_password_hash'), isNot(legacyHash));

    // Normal verification is still possible after upgrade (including incorrect password rejection)
    expect(await VaultService.verifyPassword('pin123'), isTrue);
    expect(await VaultService.verifyPassword('wrong'), isFalse);
  });

  test('Verification fails directly when no password is set', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await VaultService.isPasswordSet(), isFalse);
    expect(await VaultService.verifyPassword('anything'), isFalse);
  });
}
