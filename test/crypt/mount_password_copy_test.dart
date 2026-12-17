/// Mount point "rebuild with current safe password" regression test
///
/// Historical bug: When `CryptMountPoint.copyWith(password: x)` only passes password, the old
/// implementation executes `config!.copyWith(...)`, and config is null → throws `Null check
/// operator used on a null value`. Consequences: Vault import/in-place encryption list loading all
/// fail as long as any encrypted mount point exists.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/crypt/crypt_config.dart';
import 'package:z3nf113/services/crypt/crypt_mount.dart';

void main() {
  group('CryptMountPoint.copyWith(password:)', () {
    test('Passing only password must not throw an exception, and the password will be overwritten.', () {
      final mount = CryptMountPoint(
        physicalPath: '/storage/emulated/0/crypt',
        config: const RcloneCryptConfig(password: 'old-pass'),
      );

      // Before repair, Null check exception will be thrown here.
      final copy = mount.copyWith(password: 'new-pass');

      expect(copy.config.password, 'new-pass');
      expect(copy.physicalPath, mount.physicalPath);
      expect(copy.isSandboxMode, mount.isSandboxMode);
    });

    test('If no password is passed, the original config will be retained.', () {
      final mount = CryptMountPoint(
        physicalPath: '/storage/emulated/0/crypt',
        config: const RcloneCryptConfig(password: 'keep-me'),
      );
      final copy = mount.copyWith();
      expect(copy.config.password, 'keep-me');
    });
  });
}
