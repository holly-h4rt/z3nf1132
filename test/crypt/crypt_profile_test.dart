import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/crypt/crypt.dart';

CryptProfileService _service() =>
    CryptProfileService.withStorage(InMemoryCryptProfileStorage());

CryptProfile _profile(String name, String password, {String? id, bool isActive = false}) =>
    CryptProfile(
      id: id ?? 'id_$name',
      name: name,
      password: password,
      salt: 'salt_$name',
      filenameEncoding: FilenameEncoding.base32,
      encryptedSuffix: '.bin',
      isActive: isActive,
    );

void main() {
  group('CryptProfile name uniqueness', () {
    test('trim + ignore case and treat it as a duplicate name', () {
      final profiles = [_profile('Work', 'pw1'), _profile('Personal', 'pw2')];
      expect(
        CryptProfileService.nameExistsIn(profiles, 'Work'),
        isTrue,
      );
      expect(
        CryptProfileService.nameExistsIn(profiles, '  Work  '),
        isTrue,
      );
      expect(CryptProfileService.nameExistsIn(profiles, 'Other'), isFalse);
    });

    test('Excluding itself when editing itself does not count as duplicate name', () {
      final p = _profile('Work', 'pw1', id: 'A');
      expect(
        CryptProfileService.nameExistsIn([p], 'Work', exceptId: 'A'),
        isFalse,
      );
      expect(CryptProfileService.nameExistsIn([p], 'Work'), isTrue);
    });

    test('Empty names do not participate in duplication checking', () {
      expect(CryptProfileService.nameExistsIn([_profile('a', 'p')], ''), isFalse);
    });
  });

  group('CryptProfileService additions, deletions and modifications', () {
    test('The first file automatically becomes the default', () async {
      final s = _service();
      final created = await s.addOrUpdate(_profile('A', 'pwA'));
      expect(created.isActive, isTrue);

      final second = await s.addOrUpdate(_profile('B', 'pwB'));
      expect(second.isActive, isFalse, reason: 'The default file already exists. If you add a new file, you should not grab the default file.');
      expect((await s.activeProfile())?.id, created.id);
    });

    test('New ArgumentError thrown with duplicate name', () async {
      final s = _service();
      await s.addOrUpdate(_profile('A', 'pwA'));
      // Different id + same name = true duplicate
      expect(
        () => s.addOrUpdate(_profile('A', 'pwB', id: 'another')),
        throwsA(isA<ArgumentError>()),
      );
      // Same as id = update itself, no duplicate name should be reported
      await s.addOrUpdate(_profile('A', 'pwA2', id: 'id_A'));
      expect((await s.byId('id_A'))!.password, 'pwA2');
    });

    test('setActive will cancel the default tag of other files', () async {
      final s = _service();
      final a = await s.addOrUpdate(_profile('A', 'pwA'));
      final b = await s.addOrUpdate(_profile('B', 'pwB'));
      await s.setActive(b.id);
      expect((await s.byId(a.id))!.isActive, isFalse);
      expect((await s.byId(b.id))!.isActive, isTrue);
      expect((await s.activeProfile())?.id, b.id);
    });

    test('After deleting the default file, the first remaining one will take over and clean up the binding.', () async {
      final s = _service();
      final a = await s.addOrUpdate(_profile('A', 'pwA'));
      final b = await s.addOrUpdate(_profile('B', 'pwB'));
      await s.bindPath('/storage/emulated/0/secret', a.id);
      await s.bindPath('/storage/emulated/0/other', b.id);

      await s.delete(a.id);

      expect((await s.activeProfile())?.id, b.id);
      final bindings = await s.loadBindings();
      expect(bindings.containsKey('/storage/emulated/0/secret'), isFalse);
      expect(bindings['/storage/emulated/0/other'], b.id);
    });
  });

  group('Path binding resolution', () {
    test('Longest ancestor prefix first', () {
      final bindings = {
        '/storage/emulated/0': 'root',
        '/storage/emulated/0/a': 'a',
        '/storage/emulated/0/a/b': 'ab',
      };
      expect(
        CryptProfileService.matchBindingId(bindings, '/storage/emulated/0/a/b/c.txt'),
        'ab',
      );
      expect(
        CryptProfileService.matchBindingId(bindings, '/storage/emulated/0/a/x'),
        'a',
      );
      expect(
        CryptProfileService.matchBindingId(bindings, '/storage/emulated/0/z'),
        'root',
      );
    });

    test('Do not accidentally hit the prefix directory with the same name', () {
      final bindings = {'/storage/emulated/0/ab': 'hit'};
      expect(
        CryptProfileService.matchBindingId(bindings, '/storage/emulated/0/abc/f'),
        isNull,
      );
    });

    test('Binding takes precedence over the default file, and falls back to the default when not bound.', () async {
      final s = _service();
      final def = await s.addOrUpdate(_profile('Default', 'pwDefault'));
      final other = await s.addOrUpdate(_profile('Other', 'pwOther'));
      await s.bindPath('/storage/emulated/0/photos', other.id);

      expect(
        (await s.resolveFor('/storage/emulated/0/photos/a.jpg'))?.id,
        other.id,
      );
      expect(
        (await s.resolveFor('/storage/emulated/0/downloads/a.jpg'))?.id,
        def.id,
      );
    });

    test('Binding paths are normalized by POSIX (backslash/repeated slash/end slash)', () async {
      final s = _service();
      final p = await s.addOrUpdate(_profile('A', 'pwA'));
      await s.bindPath('\\\\storage\\\\emulated\\\\0\\\\dcim\\\\', p.id);
      expect(
        (await s.resolveFor('/storage/emulated/0/dcim/IMG.jpg'))?.id,
        p.id,
      );
    });
  });

  group('File → rclone configure', () {
    test('Convert empty salt to null (use rclone default salt)', () {
      final cfg = _profile('A', 'pw', id: 'x').copyWith(salt: '').toConfig();
      expect(cfg.salt, isNull);
      expect(cfg.password, 'pw');
      expect(cfg.filenameEncryption, FilenameEncryption.standard);
    });

    test('Configurations derived from the same file can correctly encrypt and decrypt file names.', () {
      final cfg = _profile('A', 'pwA').toConfig();
      final crypt = RcloneCrypt(config: cfg);
      final enc = crypt.encryptFileName('video.mp4');
      expect(crypt.decryptFileName(enc), 'video.mp4');
    });

    test('Files with different passwords cannot decrypt each other\'s file names', () {
      final a = RcloneCrypt(config: _profile('A', 'pwA').toConfig());
      final b = RcloneCrypt(config: _profile('B', 'pwB').toConfig());
      final enc = a.encryptFileName('secret.txt');
      expect(
        () => b.decryptFileName(enc),
        throwsA(anything),
      );
    });
  });
}
