import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/crypt/crypt_config.dart';
import 'package:z3nf113/services/crypt/crypt_mount.dart';
import 'package:z3nf113/services/crypt/remote_crypt_auto_assoc.dart';
import 'package:z3nf113/services/remote/remote_client.dart';

/// The return of "automatic association of remote encrypted files" in-place determination.
///
/// 2026-10-24 User reported a problem: After the switch is turned on, browsing the remote encrypted
/// directory is still ciphertext. The root cause is that the provider only uses the **default
/// configuration** for round-trip verification, and the encrypted upload allows specifying
/// profileId - "encrypted with B file, but the default is A". There is an overall mismatch. This
/// test locks the multi-candidate behavior of [RemoteCryptAutoAssoc] to prevent regression.
void main() {
  RcloneCryptConfig cfg({
    String password = 'master-pw',
    String? salt = 'master-salt',
    FilenameEncryption enc = FilenameEncryption.standard,
    String suffix = '.bin',
  }) => RcloneCryptConfig(
    password: password,
    salt: salt,
    filenameEncryption: enc,
    directoryNameEncryption: true,
    filenameEncoding: FilenameEncoding.base64,
    encryptedSuffix: suffix,
  );

  RemoteFileItem file(String name) => RemoteFileItem(
    name: name,
    path: '/srv/enc/$name',
    isDirectory: false,
    size: 1,
    modified: DateTime(2026, 10, 24),
  );

  RemoteFileItem dir(String name) => RemoteFileItem(
    name: name,
    path: '/srv/enc/$name',
    isDirectory: true,
    size: 0,
    modified: DateTime(2026, 10, 24),
  );

  group('RemoteCryptAutoAssoc.matchConfigIndex', () {
    test('List of ciphertexts encrypted with the same configuration → hit the configuration', () {
      final c = cfg();
      final m = CryptMountPoint(physicalPath: '/srv/enc', config: c);
      final items = [
        file(m.crypt.encryptFileName('a.jpg')),
        file(m.crypt.encryptFileName('b.mp4')),
        file(m.crypt.encryptFileName('c.txt')),
      ];
      expect(
        RemoteCryptAutoAssoc.matchConfigIndex(
          items,
          serverDir: '/srv/enc',
          configs: [c],
        ),
        0,
      );
    });

    test('B file encrypted list, default configuration mismatch ⇒ hit subsequent candidate (core regression)', () {
      final a = cfg(password: 'pw-A', salt: 'salt-A');
      final b = cfg(password: 'pw-B', salt: 'salt-B');
      final mb = CryptMountPoint(physicalPath: '/srv/enc', config: b);
      final items = [
        file(mb.crypt.encryptFileName('a.jpg')),
        file(mb.crypt.encryptFileName('b.mp4')),
      ];
      expect(
        RemoteCryptAutoAssoc.matchConfigIndex(
          items,
          serverDir: '/srv/enc',
          configs: [a, b],
        ),
        1,
      );
    });

    test('plaintext list → null', () {
      final items = [file('photo.jpg'), file('video.mp4'), dir('DCIM')];
      expect(
        RemoteCryptAutoAssoc.matchConfigIndex(
          items,
          serverDir: '/srv/enc',
          configs: [cfg()],
        ),
        isNull,
      );
    });

    test('Criterion 2: The directory name itself is ciphertext + there is only 1 ciphertext file in the directory → hit', () {
      final c = cfg();
      final m = CryptMountPoint(physicalPath: '/srv/enc', config: c);
      final cipherDirName = m.crypt.encryptDirName('Photos');
      final items = [file(m.crypt.encryptFileName('only-one.jpg'))];
      expect(
        RemoteCryptAutoAssoc.matchConfigIndex(
          items,
          serverDir: '/srv/$cipherDirName',
          configs: [c],
        ),
        0,
      );
    });

    test('Directory name plain text + single cipher text file → null (criteria one is not enough, criterion two is not satisfied)', () {
      final c = cfg();
      final m = CryptMountPoint(physicalPath: '/srv/enc', config: c);
      final items = [file(m.crypt.encryptFileName('only-one.jpg'))];
      expect(
        RemoteCryptAutoAssoc.matchConfigIndex(
          items,
          serverDir: '/srv/enc',
          configs: [c],
        ),
        isNull,
      );
    });

    test('Mixed directory: 2 ciphertext + 3 normal files (the ciphertext is in the minority) → hit', () {
      // 2026-10-24 User reported a problem: When there are ordinary files in the encrypted directory, they refuse to associate them and can only delete them.
      // Only ordinary documents will be recognized. The name-level round-trip verification is strong enough, and 2 hits will result in a conviction, regardless of the ratio.
      final c = cfg();
      final m = CryptMountPoint(physicalPath: '/srv/enc', config: c);
      final items = [
        file(m.crypt.encryptFileName('a.jpg')),
        file(m.crypt.encryptFileName('b.mp4')),
        file('plain1.txt'),
        file('plain2.txt'),
        file('plain3.txt'),
      ];
      expect(
        RemoteCryptAutoAssoc.matchConfigIndex(
          items,
          serverDir: '/srv/enc',
          configs: [c],
        ),
        0,
      );
    });

    test('Single ciphertext file + multiple ordinary files (directory name plaintext) → null', () {
      final c = cfg();
      final m = CryptMountPoint(physicalPath: '/srv/enc', config: c);
      final items = [
        file(m.crypt.encryptFileName('only-one.jpg')),
        file('plain1.txt'),
        file('plain2.txt'),
        file('plain3.txt'),
      ];
      expect(
        RemoteCryptAutoAssoc.matchConfigIndex(
          items,
          serverDir: '/srv/enc',
          configs: [c],
        ),
        isNull,
      );
    });

    test('Candidates with filenameEncryption=off are skipped', () {
      final off = cfg(enc: FilenameEncryption.off);
      final on = cfg();
      final m = CryptMountPoint(physicalPath: '/srv/enc', config: on);
      final items = [
        file(m.crypt.encryptFileName('a.jpg')),
        file(m.crypt.encryptFileName('b.mp4')),
      ];
      expect(
        RemoteCryptAutoAssoc.matchConfigIndex(
          items,
          serverDir: '/srv/enc',
          configs: [off, on],
        ),
        1,
      );
    });

    test('empty list / empty candidate → null', () {
      expect(
        RemoteCryptAutoAssoc.matchConfigIndex(
          const [],
          serverDir: '/srv/enc',
          configs: [cfg()],
        ),
        isNull,
      );
      expect(
        RemoteCryptAutoAssoc.matchConfigIndex(
          [file('a')],
          serverDir: '/srv/enc',
          configs: const [],
        ),
        isNull,
      );
    });
  });
}
