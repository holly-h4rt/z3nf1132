/// `VaultService` (Safe Unlock Access Control) Regression Test
///
/// Background: The self-developed sandbox encryption of the old version V1/V2/V3 has been **completely removed**, and `VaultService` has been removed from
/// The 1566 line has been reduced to a pure access control service and no longer participates in any encryption or decryption. Therefore this document only covers access control behavior:
/// - Set/verify unlock password
/// - Change unlock password (**instantaneously**, no more files will be re-encrypted)
/// - Judgment of "Reset Unlock Password" for users who upgraded from the old version
///
/// ⚠️Historical pitfall: The access control hash must remain `sha256(password + salt)` and use the
/// two keys `vault_salt` / `vault_password_hash`. Old users’ original passwords can be directly
/// unlocked.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:z3nf113/services/vault_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
  });

  group('Unlock password access', () {
    test('False when not set, true when set', () async {
      expect(await VaultService.isPasswordSet(), isFalse);
      await VaultService.setPassword('abcd');
      expect(await VaultService.isPasswordSet(), isTrue);
    });

    test('Verification: Pass correctly, reject if wrong', () async {
      const pw = 'correct horse battery staple';
      await VaultService.setPassword(pw);
      expect(await VaultService.verifyPassword(pw), isTrue);
      expect(await VaultService.verifyPassword('wrong'), isFalse);
    });

    test('If no password is set, any input will not pass.', () async {
      expect(await VaultService.verifyPassword('anything'), isFalse);
    });

    test('Change password: the old password becomes invalid, the new password takes effect, and false is returned when the old password is incorrect.', () async {
      const oldPw = 'old-pw-123';
      const newPw = 'new-pw-456';
      await VaultService.setPassword(oldPw);

      // The old password is wrong → Refuse to change
      expect(await VaultService.changePassword('bad-pw', newPw), isFalse);
      expect(await VaultService.verifyPassword(oldPw), isTrue);

      expect(await VaultService.changePassword(oldPw, newPw), isTrue);
      expect(await VaultService.verifyPassword(oldPw), isFalse);
      expect(await VaultService.verifyPassword(newPw), isTrue);
    });

    test('Changing encryption does not rely on any file system operations (access control and encryption have been completely decoupled)', () async {
      // The old implementation re-encrypted hidden files piece by piece; SharedPreferences is now written only once.
      // It is asserted here that the encryption change can be successful instantaneously even without any files/mount points.
      await VaultService.setPassword('pw-0000');
      expect(await VaultService.changePassword('pw-0000', 'pw-1111'), isTrue);
      expect(await VaultService.verifyPassword('pw-1111'), isTrue);
    });
  });

  group('Judgment for users upgrading from old versions', () {
    test('Legacy V2 verification token present and no access credentials → Requires reset', () async {
      SharedPreferences.setMockInitialValues({
        'vault_v2_pwcheck': 'legacy-token',
      });
      expect(await VaultService.isPasswordSet(), isFalse);
      expect(await VaultService.needsUnlockPasswordReset(), isTrue);
    });

    test('Access credentials set → No reset required', () async {
      await VaultService.setPassword('abcd');
      expect(await VaultService.needsUnlockPasswordReset(), isFalse);
    });

    test('New users (without any old keys) → No need to "reset", go through the first-time setup process', () async {
      expect(await VaultService.needsUnlockPasswordReset(), isFalse);
    });
  });
}
