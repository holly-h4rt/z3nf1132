import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/services/crypt/crypt_config.dart';
import 'package:z3nf113/services/crypt/crypt_mount.dart';
import 'package:z3nf113/services/crypt/crypt_operations.dart';

/// The progress callback when "copying/cutting files into an encrypted directory" must be a return
/// of byte-level increments.
///
/// Overriding user feedback: When pasting files into an encrypted folder, the dialog progress bar
/// does not have any real-time progress (the outer circle only jumps between items, the inner
/// circle is always 0, and the rate always displays "—").
///
/// Root cause: The encrypted paste link uses the "non-destructive write target"
/// [CryptOperations.encryptFileTo] / [CryptOperations.decryptFileTo], and these two methods
/// originally did not have the `onFileProgress` parameter - only the local version `encryptFile` /
/// `decryptFile` had it. The provider cannot get any byte callback and can only compile a fake
/// progress according to the "number of entries".
///
/// Assert contract:
/// 1. The callback is called multiple times (block by 64KiB) instead of jumping once at the end;
/// 2. Bytes increase monotonically and do not roll back;
/// 3. The last `bytes` == the total bytes of the source file, and the denominator `total` == the size of the source file;
/// 4. A 0-byte file does not generate a callback (the denominator is therefore 0, and the caller must align the first and last frames by itself).
void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('crypt_copy_progress_');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  RcloneCryptConfig cfg() => RcloneCryptConfig(
        password: 'master-pw',
        salt: 'master-salt',
        filenameEncryption: FilenameEncryption.standard,
        directoryNameEncryption: true,
        filenameEncoding: FilenameEncoding.base64,
        encryptedSuffix: '.bin',
      );

  CryptMountPoint mountFor(Directory dir) =>
      CryptMountPoint(physicalPath: dir.path, config: cfg(), name: p.basename(dir.path));

  /// Generate test files with verifiable content (byte values are reproducible, making round-trip
  /// comparison easy).
  List<int> payload(int size) =>
      List<int>.generate(size, (i) => (i * 31 + 7) & 0xff);

  group('encryptFileTo progress callback', () {
    test('Multi-chunked files: multiple callbacks, monotonic increase, total bytes reached last time', () async {
      final m = mountFor(root);
      final ops = CryptOperations(m);

      final bytes = payload(300 * 1024); // 5 64KiB chunks
      final src = File(p.join(root.path, 'big.mp4'));
      await src.writeAsBytes(bytes);

      final seen = <int>[];
      var reportedTotal = -1;
      final out = await ops.encryptFileTo(
        src.path,
        p.join(root.path, 'big.enc.bin'),
        onFileProgress: (b, t) {
          seen.add(b);
          reportedTotal = t;
        },
      );

      expect(reportedTotal, bytes.length, reason: 'The denominator must be the total bytes of the source file');
      expect(seen.length, greaterThan(1),
          reason: 'Must be called back block by block; calling back only once means the progress bar jumps directly to 100%');
      expect(seen.last, bytes.length, reason: 'The total number of bytes must be reached for the last time, otherwise the progress bar will never be filled up.');
      for (var i = 1; i < seen.length; i++) {
        expect(seen[i], greaterThan(seen[i - 1]), reason: 'Bytes must be monotonically increasing');
      }
      expect(File(out).existsSync(), isTrue);
      expect(await src.length(), bytes.length, reason: 'Copy semantics: keep source files');
    });

    test('A 0-byte file does not generate a callback (the denominator is 0, and the first and last frames are aligned by the caller)', () async {
      final m = mountFor(root);
      final ops = CryptOperations(m);

      final src = File(p.join(root.path, 'empty.txt'));
      await src.writeAsBytes(const []);

      final seen = <int>[];
      await ops.encryptFileTo(
        src.path,
        p.join(root.path, 'empty.enc.bin'),
        onFileProgress: (b, t) => seen.add(b),
      );

      expect(seen, isEmpty);
    });
  });

  group('decryptFileTo progress callback', () {
    test('Round trip: After encryption, decrypt back to the original text, and the decryption process is also reported block by block.', () async {
      final m = mountFor(root);
      final ops = CryptOperations(m);

      final bytes = payload(220 * 1024);
      final src = File(p.join(root.path, 'video.mp4'));
      await src.writeAsBytes(bytes);

      final encPath = await ops.encryptFileTo(
        src.path,
        p.join(root.path, 'video.enc.bin'),
      );

      final seen = <int>[];
      var reportedTotal = -1;
      final plainPath = await ops.decryptFileTo(
        encPath,
        p.join(root.path, 'video.out.mp4'),
        onFileProgress: (b, t) {
          seen.add(b);
          reportedTotal = t;
        },
      );

      expect(seen.length, greaterThan(1), reason: 'Decryption must also be called back block by block');
      expect(seen.last, reportedTotal);
      expect(reportedTotal, await File(encPath).length(),
          reason: 'Decryption denominator takes source ciphertext size');
      for (var i = 1; i < seen.length; i++) {
        expect(seen[i], greaterThan(seen[i - 1]));
      }

      final roundTrip = await File(plainPath).readAsBytes();
      expect(roundTrip.length, bytes.length);
      expect(roundTrip, equals(bytes), reason: 'Encryption and decryption round-trips must be byte consistent');
    });
  });
}
