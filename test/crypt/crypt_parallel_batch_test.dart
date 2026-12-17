import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/services/crypt/crypt_batch_runner.dart';
import 'package:z3nf113/services/crypt/rclone_crypt.dart';

/// Literal copy of `CryptOperations.tmpSuffix`: import is deliberately omitted here. It is a mark
/// of "unfinished writing" on the disk. The price of changing the name is that the remaining dirty
/// files are regarded as official products, so let the test pin it independently. If it is changed,
/// it will be red.
const String kTmpSuffix = '.zencrypt_tmp';

/// The return of the batch "in-place" encryption and decryption parallel executor
/// (`CryptBatchRunner`).
///
/// This is the **encryption** function. The test must prove that "the data is not corrupted", not
/// just "it runs through":
///
/// 1. **Zero changes to disk format**: The product is still in rclone format (32 B header + plain text per 64 KiB
/// block + 16 B tag), the length formula is consistent, and the file header magic is correct - only in this way can we continue with
/// rclone / OpenList interoperability. The length formula is calculated independently in this test and is not reused.
/// `calculateEncryptedSize`, otherwise the formula will be wrong when the error is corrected.
/// 2. **Reducible**: The ciphertext encrypted in parallel must be restored to the original text using a **single-threaded** decryptor
/// **Byte-for-byte identical** contents.
/// 3. **Parallel == Sequential**: Decryption is deterministic, the same ciphertext goes through `workers=1` and
/// `workers=4` Both paths must give exactly the same bytes.
/// 4. **Progress Contract**: `onBytes` monotonically increases and converges to the total bytes; `onJobDone` times == number of jobs.
/// 5. **Atomic write and failure handling**: The source file is deleted, no `*.zencrypt_tmp` remains, and mtime is retained;
/// An exception is thrown when the job fails and the source file is intact.
void main() {
  final crypt = RcloneCrypt(
    config: const RcloneCryptConfig(
      password: 'parallel-batch-test',
      salt: 'parallel-batch-salt',
      filenameEncoding: FilenameEncoding.base32,
    ),
  );

  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('zf_batch_');
  });

  tearDown(() async {
    if (await root.exists()) {
      try {
        await root.delete(recursive: true);
      } catch (_) {}
    }
  });

  /// Create a test tree and return "relative path -> original bytes".
  ///
  /// The size deliberately covers three types of boundaries: empty file, less than one block, and
  /// non-full block (the tail block is not full).
  Map<String, Uint8List> buildTree(Directory dir) {
    final rand = Random(20260927);
    final spec = <String, int>{
      'empty.dat': 0,
      'tiny.dat': 100,
      'a.dat': 1024 * 1024 + 12345, // Non-whole piece: Check "The last piece is not satisfied"
      'sub/b.dat': 1024 * 1024, // Exactly one piece
      'sub/deep/c.dat': 1024 * 1024 * 3,
    };
    final out = <String, Uint8List>{};
    for (final e in spec.entries) {
      final f = File(p.join(dir.path, p.joinAll(e.key.split('/'))));
      f.parent.createSync(recursive: true);
      final data = Uint8List(e.value);
      // Just do it sparsely (full filling is a waste of time), but make sure the length and content are reproducible
      for (var i = 0; i < data.length; i += 4093) {
        data[i] = rand.nextInt(256);
      }
      f.writeAsBytesSync(data);
      out[e.key] = data;
    }
    return out;
  }

  /// Calculate the job list according to the rules of `encryptDirectory` / `decryptDirectory`
  /// (original: product and source are in the same directory and have the same directory name).
  List<CryptBatchJob> buildJobs(Directory dir, {required bool encrypting}) {
    final files =
        dir
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => !f.path.endsWith(kTmpSuffix))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));

    return files.map((f) {
      final base = p.basename(f.path);
      final targetName = encrypting
          ? crypt.encryptFileName(base)
          : crypt.decryptFileName(base);
      final target = p.join(f.parent.path, targetName);
      final stat = f.statSync();
      return CryptBatchJob(
        srcPath: f.path,
        targetPath: target,
        tmpPath: '$target$kTmpSuffix',
        readBytes: stat.size,
        modifiedMs: stat.modified.millisecondsSinceEpoch,
      );
    }).toList();
  }

  /// Whole file restore with **single thread** decryptor (independent of runner's verification
  /// path).
  Uint8List decryptWholeFile(String path) {
    final dec = crypt.createDecrypter();
    final out = BytesBuilder();
    out.add(dec.process(File(path).readAsBytesSync()));
    out.add(dec.finish());
    return out.toBytes();
  }

  /// The expected ciphertext length of rclone crypt - push it once independently, **not reused**
  /// `calculateEncryptedSize`.
  int expectEncryptedSize(int plainSize) {
    if (plainSize == 0) return fileHeaderSize;
    final full = plainSize ~/ cryptBlockSize;
    final rest = plainSize % cryptBlockSize;
    var size = fileHeaderSize + full * (cryptBlockSize + blockOverhead);
    if (rest > 0) size += rest + blockOverhead;
    return size;
  }

  String encryptedPathOf(String rootPath, String rel) {
    final dir = rel.contains('/')
        ? p.join(
            rootPath,
            p.joinAll(rel.split('/').sublist(0, rel.split('/').length - 1)),
          )
        : rootPath;
    return p.join(dir, crypt.encryptFileName(p.basename(rel)));
  }

  List<File> tmpLeftovers(Directory dir) => dir
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith(kTmpSuffix))
      .toList();

  // ==================================================================
  group('Disk format: continued interoperability with rclone / OpenList', () {
    test('The ciphertext length conforms to the rclone formula and is consistent with calculateEncryptedSize', () async {
      final original = buildTree(root);
      final jobs = buildJobs(root, encrypting: true);

      expect(
        jobs.fold<int>(0, (s, j) => s + j.readBytes),
        greaterThanOrEqualTo(CryptBatchRunner.minBytesForIsolate),
        reason: 'This use case should take parallel branches (the total amount needs to be ≥ minBytesForIsolate)',
      );

      await CryptBatchRunner.run(
        dataKey: crypt.derivedKeys.dataKey,
        jobs: jobs,
        encrypting: true,
        workers: 4,
      );

      for (final e in original.entries) {
        final enc = File(encryptedPathOf(root.path, e.key));
        expect(enc.existsSync(), isTrue, reason: 'Missing ciphertext: ${e.key}');
        expect(
          enc.lengthSync(),
          expectEncryptedSize(e.value.length),
          reason: 'The ciphertext length does not match the rclone formula: ${e.key}',
        );
        // Cross-check with the library’s built-in formula (errors will be missed only if both sides are corrected at the same time)
        expect(
          enc.lengthSync(),
          calculateEncryptedSize(e.value.length),
          reason: 'Inconsistent with calculateEncryptedSize: ${e.key}',
        );
      }
    });

    test('The file header magic is RCLONE\\0\\0', () async {
      final original = buildTree(root);
      await CryptBatchRunner.run(
        dataKey: crypt.derivedKeys.dataKey,
        jobs: buildJobs(root, encrypting: true),
        encrypting: true,
        workers: 4,
      );

      for (final key in original.keys) {
        final head = File(encryptedPathOf(root.path, key)).readAsBytesSync();
        expect(
          head.sublist(0, fileMagicSize),
          fileHeaderMagicBytes,
          reason: 'File header magic error: $key',
        );
        expect(head.length, greaterThanOrEqualTo(fileHeaderSize));
      }
    });

    test('The products of parallel encryption can be restored byte-by-byte using a single-threaded decryptor', () async {
      final original = buildTree(root);
      await CryptBatchRunner.run(
        dataKey: crypt.derivedKeys.dataKey,
        jobs: buildJobs(root, encrypting: true),
        encrypting: true,
        workers: 4,
      );

      for (final e in original.entries) {
        final restored = decryptWholeFile(encryptedPathOf(root.path, e.key));
        expect(restored, orderedEquals(e.value), reason: 'Parallel encryption products cannot be restored: ${e.key}');
      }
    });
  });

  // ==================================================================
  group('Parallel paths are equivalent to sequential fallback', () {
    test('The same ciphertext: workers=1 and workers=4 have the same decryption results byte by byte.', () async {
      // First encrypt a ciphertext in parallel, and then use two paths to decrypt it (decryption is deterministic,
      // Therefore bytes can be compared directly; encryption with random nonces cannot be compared like this).
      final original = buildTree(root);
      await CryptBatchRunner.run(
        dataKey: crypt.derivedKeys.dataKey,
        jobs: buildJobs(root, encrypting: true),
        encrypting: true,
        workers: 4,
      );

      final seqRoot = await Directory.systemTemp.createTemp('zf_batch_seq_');
      final parRoot = await Directory.systemTemp.createTemp('zf_batch_par_');
      try {
        for (final base in [seqRoot, parRoot]) {
          for (final e in original.entries) {
            // ⚠️ You must keep the [ciphertext file name] when copying: these two directories will be moved next
            // buildJobs(encrypting: false) will base32 decrypt the file name.
            // If the clear text name is used, buildJobs will feed the clear text name into decryptFileName.
            // ⇒ base32 decoding directly throws FormatException (for example, the character 'F' is illegal).
            final parts = e.key.split('/');
            final relEncrypted = p.joinAll([
              ...parts.sublist(0, parts.length - 1),
              crypt.encryptFileName(parts.last),
            ]);
            final dst = File(p.join(base.path, relEncrypted));
            dst.parent.createSync(recursive: true);
            File(encryptedPathOf(root.path, e.key)).copySync(dst.path);
          }
        }

        await CryptBatchRunner.run(
          dataKey: crypt.derivedKeys.dataKey,
          jobs: buildJobs(seqRoot, encrypting: false),
          encrypting: false,
          workers: 1, // Force sequence rollback
        );
        await CryptBatchRunner.run(
          dataKey: crypt.derivedKeys.dataKey,
          jobs: buildJobs(parRoot, encrypting: false),
          encrypting: false,
          workers: 4,
        );

        for (final e in original.entries) {
          final seq = File(p.join(seqRoot.path, p.joinAll(e.key.split('/'))));
          final par = File(p.join(parRoot.path, p.joinAll(e.key.split('/'))));
          expect(seq.existsSync(), isTrue, reason: 'Sequential path not restored: ${e.key}');
          expect(par.existsSync(), isTrue, reason: 'Parallel paths not restored: ${e.key}');
          expect(
            par.readAsBytesSync(),
            orderedEquals(seq.readAsBytesSync()),
            reason: 'The results of the two paths are inconsistent: ${e.key}',
          );
          expect(
            par.readAsBytesSync(),
            orderedEquals(e.value),
            reason: 'Inconsistent with the original text: ${e.key}',
          );
        }
      } finally {
        for (final d in [seqRoot, parRoot]) {
          if (await d.exists()) {
            try {
              await d.delete(recursive: true);
            } catch (_) {}
          }
        }
      }
    });

    test('When the total amount is lower than the threshold, the sequential path is automatically rolled back, and the result is also correct.', () async {
      await File(
        p.join(root.path, 'small.dat'),
      ).writeAsBytes(Uint8List(64 * 1024));
      final jobs = buildJobs(root, encrypting: true);
      expect(
        jobs.single.readBytes,
        lessThan(CryptBatchRunner.minBytesForIsolate),
        reason: 'Prefix: A single small file should trigger a sequential rollback',
      );

      await CryptBatchRunner.run(
        dataKey: crypt.derivedKeys.dataKey,
        jobs: jobs,
        encrypting: true,
        workers: 4, // Even if 4 is given, it will be rolled back because the total amount is insufficient.
      );

      expect(tmpLeftovers(root), isEmpty);
      expect(
        decryptWholeFile(encryptedPathOf(root.path, 'small.dat')),
        orderedEquals(Uint8List(64 * 1024)),
      );
    });

    test('The default number of shards is in the range [1, maxWorkers]', () {
      final n = CryptBatchRunner.defaultWorkerCount();
      expect(n, greaterThanOrEqualTo(1));
      expect(n, lessThanOrEqualTo(CryptBatchRunner.maxWorkers));
    });
  });

  // ==================================================================
  group('progress contract', () {
    test('onBytes increases monotonically and converges to the total bytes; onJobDone == number of jobs', () async {
      buildTree(root);
      final jobs = buildJobs(root, encrypting: true);
      final totalBytes = jobs.fold<int>(0, (s, j) => s + j.readBytes);

      var last = -1;
      var monotonic = true;
      var jobDone = 0;
      var sawTotal = false;

      await CryptBatchRunner.run(
        dataKey: crypt.derivedKeys.dataKey,
        jobs: jobs,
        encrypting: true,
        workers: 4,
        onBytes: (b, t) {
          if (b < last) monotonic = false;
          last = b;
          expect(t, totalBytes, reason: 'The total number of bytes should be constant');
          if (b == totalBytes) sawTotal = true;
        },
        onJobDone: () => jobDone++,
      );

      expect(monotonic, isTrue, reason: 'The progress must not go back (it once jumped back because the single block increment was regarded as the cumulative value)');
      expect(jobDone, jobs.length);
      expect(sawTotal, isTrue, reason: 'Must eventually reach 100%');
    });

    test('Empty job list: return immediately without callback', () async {
      var called = false;
      await CryptBatchRunner.run(
        dataKey: crypt.derivedKeys.dataKey,
        jobs: const <CryptBatchJob>[],
        encrypting: true,
        workers: 4,
        onBytes: (bytes, total) => called = true,
        onJobDone: () => called = true,
      );
      expect(called, isFalse);
    });
  });

  // ==================================================================
  group('Atomic writes and failure handling', () {
    test('The source file is deleted, no temporary files remain, and mtime is retained.', () async {
      final original = buildTree(root);
      final jobs = buildJobs(root, encrypting: true);
      final srcPaths = jobs.map((j) => j.srcPath).toList();

      // Pin a past timestamp to verify that setLastModified really takes effect
      final stamp = DateTime(2020, 1, 2, 3, 4, 5);
      for (final j in jobs) {
        File(j.srcPath).setLastModifiedSync(stamp);
      }
      final jobsWithStamp = buildJobs(root, encrypting: true);
      expect(jobsWithStamp.length, jobs.length);

      await CryptBatchRunner.run(
        dataKey: crypt.derivedKeys.dataKey,
        jobs: jobsWithStamp,
        encrypting: true,
        workers: 4,
      );

      for (final s in srcPaths) {
        expect(File(s).existsSync(), isFalse, reason: 'The source file was not deleted: $s');
      }
      expect(tmpLeftovers(root), isEmpty, reason: 'There is *.zencrypt_tmp leftover');

      for (final e in original.entries) {
        final mtime = File(
          encryptedPathOf(root.path, e.key),
        ).lastModifiedSync();
        expect(
          mtime.difference(stamp).inSeconds.abs(),
          lessThanOrEqualTo(2), // File system timestamp precision (FAT system) is calculated in 2 seconds
          reason: 'mtime not reserved: ${e.key} -> $mtime',
        );
      }
    });

    test('Job failure: exception thrown, no temporary files remaining, source files intact', () async {
      // Deliberately make enough 5 MiB to make this batch of jobs **really go through parallel branches** - the failure occurs in the worker
      // If the other shards are forcibly killed, then "Forced killing interrupts disk writing ⇒ leaving *.zencrypt_tmp"
      // This type of dirty state only occurs on parallel paths.
      final good = File(p.join(root.path, 'good.dat'))
        ..writeAsBytesSync(Uint8List(5 * 1024 * 1024));
      final goodTarget = p.join(root.path, crypt.encryptFileName('good.dat'));
      final badTarget = p.join(root.path, crypt.encryptFileName('missing.dat'));

      final jobs = <CryptBatchJob>[
        CryptBatchJob(
          srcPath: good.path,
          targetPath: goodTarget,
          tmpPath: '$goodTarget$kTmpSuffix',
          readBytes: good.lengthSync(),
          modifiedMs: good.statSync().modified.millisecondsSinceEpoch,
        ),
        CryptBatchJob(
          srcPath: p.join(root.path, 'missing.dat'), // Does not exist → must fail
          targetPath: badTarget,
          tmpPath: '$badTarget$kTmpSuffix',
          readBytes: 1024,
          modifiedMs: DateTime.now().millisecondsSinceEpoch,
        ),
      ];

      await expectLater(
        CryptBatchRunner.run(
          dataKey: crypt.derivedKeys.dataKey,
          jobs: jobs,
          encrypting: true,
          workers: 4,
        ),
        throwsA(isA<Object>()),
      );

      expect(tmpLeftovers(root), isEmpty, reason: 'Temporary files for failed jobs must be cleaned up');
      expect(
        good.existsSync() || File(goodTarget).existsSync(),
        isTrue,
        reason: 'If you fail, you must not lose the source file (either it is still a source file, or it has become a product)',
      );
    });
  });
}
