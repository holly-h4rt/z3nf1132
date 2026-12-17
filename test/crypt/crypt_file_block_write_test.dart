/// CryptFile block-level random write regression (2026-10-02 rewrite write implementation).
///
/// The old implementation reads all `[0..offset)` plaintext into memory and re-encrypts and rewrites the entire file;
/// The new implementation takes advantage of the property of rclone crypt that "each nonce is derived from the block number and is independent between blocks".
/// Block-level read-modify-write. This test nails two invariants:
/// 1. The plain text content after writing = `[0..offset)` original text + new data (the excess part is truncated);
/// 2. The product is byte-for-byte compatible with the stream encryption format (can be fully decrypted with RcloneStreamDecrypter).
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/crypt/crypt.dart';

/// Simple byte collector (BytesBuilder is ambiguous when dart:io and dart:typed_data are imported
/// at the same time).
class _Collector {
  final List<int> _out = <int>[];
  void add(List<int> bytes) => _out.addAll(bytes);
  Uint8List take() => Uint8List.fromList(_out);
}

void main() {
  late Directory tmp;
  final crypt = RcloneCrypt(
    config: const RcloneCryptConfig(password: 'test-password', salt: 'test-salt'),
  );

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('z3nf113_cfw_test');
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('Intermediate cross-block writes: overwrite and truncate (consistent with old implementation semantics)', () async {
    final path = '${tmp.path}/a.bin';
    final original = List<int>.generate(150000, (i) => i & 0xFF); // span 3 blocks
    final cf = await CryptFile.open(path, crypt, mode: CryptFileMode.write);
    await cf.write(0, original);
    await cf.close();

    // Writing across block boundaries (block size 64KiB, 60000..70000 across 65536 boundaries).
    // Semantics: Overwrite from offset, file length after writing = offset + data.length (truncated).
    final patch = List<int>.generate(10000, (i) => (i * 13 + 7) & 0xFF);
    final cf2 = await CryptFile.open(path, crypt, mode: CryptFileMode.append);
    expect(cf2.length, original.length);
    await cf2.write(60000, patch);
    expect(cf2.length, 70000);
    await cf2.close();

    final cf3 = await CryptFile.open(path, crypt, mode: CryptFileMode.read);
    final out = await cf3.read(0);
    await cf3.close();
    expect(out.length, 70000);
    expect(out.sublist(0, 60000), original.sublist(0, 60000), reason: 'The content remains unchanged before the patch');
    expect(out.sublist(60000), patch, reason: 'Patch content is correct (then truncated)');
  });

  test('Writes truncate excess (consistent with old implementation semantics)', () async {
    final path = '${tmp.path}/b.bin';
    final original = List<int>.generate(100000, (i) => i & 0xFF);
    final cf = await CryptFile.open(path, crypt, mode: CryptFileMode.write);
    await cf.write(0, original);
    await cf.close();

    final cf2 = await CryptFile.open(path, crypt, mode: CryptFileMode.append);
    await cf2.write(100, [9, 9, 9]); // new length = 103 < old length
    await cf2.close();

    final cf3 = await CryptFile.open(path, crypt, mode: CryptFileMode.read);
    final out = await cf3.read(0);
    await cf3.close();
    expect(out.length, 103);
    expect(out.sublist(0, 100), original.sublist(0, 100));
    expect(out.sublist(100), [9, 9, 9]);
  });

  test('When the offset exceeds the end of the file, it is processed as append.', () async {
    final path = '${tmp.path}/c.bin';
    final cf = await CryptFile.open(path, crypt, mode: CryptFileMode.write);
    await cf.write(0, [1, 2, 3]);
    await cf.close();

    final cf2 = await CryptFile.open(path, crypt, mode: CryptFileMode.append);
    await cf2.write(99999, [4, 5]); // Far longer than the old length → appended immediately after the old content
    await cf2.close();

    final cf3 = await CryptFile.open(path, crypt, mode: CryptFileMode.read);
    final out = await cf3.read(0);
    await cf3.close();
    expect(out, [1, 2, 3, 4, 5]);
  });

  test('The product is byte-for-byte compatible with the streaming encryption format (RcloneStreamDecrypter can fully decrypt it)', () async {
    final path = '${tmp.path}/d.bin';
    final original = List<int>.generate(140000, (i) => (i * 31 + 5) & 0xFF);
    final cf = await CryptFile.open(path, crypt, mode: CryptFileMode.write);
    await cf.write(0, original);
    // Change the intermediate content again on the same open handle: file after writing = original [0..70000) + new 3 bytes
    await cf.write(70000, [42, 43, 44]);
    await cf.close();

    final encBytes = await File(path).readAsBytes();
    final decrypter = RcloneStreamDecrypter(dataKey: crypt.derivedKeys.dataKey);
    final plain = _Collector();
    plain.add(decrypter.process(encBytes));
    plain.add(decrypter.finish());

    final expected = List<int>.of(original).sublist(0, 70000)..addAll([42, 43, 44]);
    expect(plain.take(), expected);
  });
}
