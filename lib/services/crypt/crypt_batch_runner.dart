/// **Multiple isolate parallel** executors for batch "in-place" encryption/decryption.
///
/// ## Why is it needed?
///
/// The cryptography of the data plane is XSalsa20-Poly1305 (`pinenacl` = TweetNaCl transplantation)
/// implemented in pure Dart. The measured native throughput is only **8.6 MiB/s** (encryption) /
/// **13 MiB/s** (decryption), and the streaming packaging of Z3nF113 is already close to this
/// ceiling - that is to say, there is no room for optimization in the packaging layer. The only
/// effective way is "multi-core parallelism", and Dart is single-threaded: use `Future.wait` to
/// concurrently perform multiple CPU intensive tasks ** without any acceleration **, and isolate
/// must be used.
///
/// Actual measurement (4 cores): Compared with the sequential processing of a single isolate, 4
/// sharded isolates get **2.4×** (and this number is dragged down by I/O written to disk by the
/// test script itself, so it is actually higher); the handshake cost of `Isolate.spawn` is only
/// **1.77 ms**, so it is cost-effective to start isolates by "batch" instead of "file".
///
/// ## design
///
/// - **Greedy sharding by volume**: Jobs are sent to the shard with the smallest current accumulated bytes in descending order of size.
/// Avoid the long tail of "one 1 GiB file + 99 1 KiB files".
/// - **Only 32 bytes are transmitted `dataKey`**: Scrypt is derived (measured cold start 700~800 ms) by the host
/// The isolate is completed once, and the derived result is directly used to build `RcloneStreamEncrypter` in the worker.
/// Never rerun Scrypt.
/// - **Zero change in disk format**: The worker internally uses exactly the same isolate as the main isolate
/// `RcloneStreamEncrypter` / `RcloneStreamDecrypter`, header, 64 KiB chunks,
/// The 16 B tags are all the same, and the product is still 100% interoperable with rclone / OpenList.
/// - **Atomic writing remains unchanged**: Write `*.zencrypt_tmp` first → delete the source → rename after success, and only keep the source file if it fails.
/// - **Progress**: The outer circle (number of files) is accumulated by the main isolate according to "Job Complete"; the inner circle (bytes) is changed to
/// **Aggregation of bytes for the entire batch** (originally "current file" granularity). After parallelization, multiple files will be
/// When a byte event is generated, using single file semantics will cause the inner circle to jitter back and forth; after changing to an aggregate value, the inner circle will increase monotonically.
/// And the outer ring is still the number of files, and the semantics of the two rings are clearer.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'stream_cipher.dart';

/// An "in-place encryption/decryption" job: read [srcPath], write [targetPath], delete the source
/// file.
///
/// The semantics are exactly the same as `CryptOperations.encryptFile` / `decryptFile` (first write
/// [tmpPath], then `setLastModified([modifiedMs])`, and finally delete the source + change the
/// name).
class CryptBatchJob {
  /// Source file (plaintext when encrypted, ciphertext when decrypted)
  final String srcPath;

  /// product final path
  final String targetPath;

  /// Temporary file path for atomic writing (consistent with `CryptOperations.tmpSuffix` splicing
  /// rules)
  final String tmpPath;

  /// The number of bytes to be read: the size of plain text when encrypting, and the size of cipher
  /// text when decrypting. Also used as a weight for the progress denominator.
  final int readBytes;

  /// The modification time (millisecond timestamp) to be retained on the product
  final int modifiedMs;

  const CryptBatchJob({
    required this.srcPath,
    required this.targetPath,
    required this.tmpPath,
    required this.readBytes,
    required this.modifiedMs,
  });
}

/// Parallel executor for batch in-place encryption/decryption. See the file header comments for
/// usage.
class CryptBatchRunner {
  CryptBatchRunner._();

  /// The block size for a single read. Actual measurement: 64 KiB / 256 KiB / 1 MiB. There is no
  /// difference in throughput among the three block sizes (cryptography itself is the bottleneck).
  /// Taking 1 MiB only means fewer system calls.
  static const int readChunkSize = 1024 * 1024;

  /// When the total amount is lower than this, isolate is not available: the total time required
  /// for small batches is already on the millisecond level, and isolate only increases the
  /// complexity (ramp up also takes hundreds of milliseconds).
  static const int minBytesForIsolate = 4 * 1024 * 1024;

  /// The upper limit of the number of shards. Deliberately conservative: devices usually only
  /// provide 4~8 cores, leaving cores for UI and `media_kit`.
  static const int maxWorkers = 4;

  /// Default number of shards = min(number of cores, [maxWorkers]), single-core devices return 1
  /// (step back in order).
  static int defaultWorkerCount() {
    final cores = Platform.numberOfProcessors;
    if (cores <= 1) return 1;
    return math.min(cores, maxWorkers);
  }

  /// Execute a batch of **in-place** encryption/decryption jobs in parallel.
  ///
  /// [encrypting] true = encryption, false = decryption. [onBytes] receives **processed bytes of
  /// the entire batch / total bytes of the entire batch** (monotonically increasing). [onJobDone]
  /// Callback once every time a job is completed (for the caller to accumulate the file number
  /// progress). [workers] For test injection only; defaults to [defaultWorkerCount].
  ///
  /// Failure of any job will kill the remaining isolates, clean up the unfinished `*.zencrypt_tmp`,
  /// and throw an exception** (completed jobs will not be rolled back, which is consistent with the
  /// semantics of the original sequential implementation: no dirty files will be left on the disk
  /// after the failure, and the source files will remain intact).
  static Future<void> run({
    required Uint8List dataKey,
    required List<CryptBatchJob> jobs,
    required bool encrypting,
    void Function(int bytes, int total)? onBytes,
    void Function()? onJobDone,
    int? workers,
  }) async {
    if (jobs.isEmpty) return;

    var totalBytes = 0;
    for (final j in jobs) {
      totalBytes += j.readBytes;
    }

    final workerCount = workers ?? defaultWorkerCount();
    if (workerCount <= 1 || totalBytes < minBytesForIsolate) {
      _runSequential(
        dataKey: dataKey,
        jobs: jobs,
        encrypting: encrypting,
        totalBytes: totalBytes,
        onBytes: onBytes,
        onJobDone: onJobDone,
      );
      return;
    }

    final shardCount = math.min(workerCount, jobs.length);
    final shards = _partition(jobs, shardCount);

    final msgPort = ReceivePort();
    final exitPort = ReceivePort();
    final done = Completer<void>();
    final allExited = Completer<void>();
    final isolates = <Isolate>[];
    final shardBytes = List<int>.filled(shardCount, 0);

    var terminalCount = 0;
    var jobDoneCount = 0;
    var exitedCount = 0;
    var failed = false;
    var spawnDone = false;
    Object? failure;
    StackTrace? failureStack;

    void fail(Object error, StackTrace stack) {
      if (failed) return;
      failed = true;
      failure = error;
      failureStack = stack;
      done.completeError(error, stack);
    }

    /// It is considered "clean" only when all spawned shards have exited. The judgment is allowed
    /// only after the spawn cycle is completed - otherwise, if the exit event of shard 0 is
    /// received in the middle of the cycle, it will be mistakenly judged as "all stopped".
    void maybeCompleteExits() {
      if (spawnDone &&
          exitedCount >= isolates.length &&
          !allExited.isCompleted) {
        allExited.complete();
      }
    }

    msgPort.listen((Object? raw) {
      if (raw is! Map) return;
      final shard = raw['shard'] as int? ?? 0;

      final error = raw['error'];
      if (error != null) {
        fail(
          StateError('Batch encryption/decryption shard $shard failed: $error'),
          StackTrace.fromString('${raw['stack']}'),
        );
        return;
      }

      if (raw['job'] == true) {
        jobDoneCount++;
        onJobDone?.call();
        return;
      }

      if (raw['bytes'] != null) {
        shardBytes[shard] = raw['bytes'] as int;
        if (onBytes != null) {
          var sum = 0;
          for (final b in shardBytes) {
            sum += b;
          }
          onBytes(sum > totalBytes ? totalBytes : sum, totalBytes);
        }
        return;
      }

      if (raw['done'] == true) {
        terminalCount++;
        if (terminalCount == shardCount && !failed) {
          done.complete();
        }
      }
    });

    exitPort.listen((_) {
      exitedCount++;
      maybeCompleteExits();
      if (exitedCount < shardCount) return;
      // ⚠️ `done` Go to msgPort, exit notification goes to exitPort, **There is no arrival sequence between the two ports
      // Guaranteed** - The last shard may be "observed for exit first, and then its done".
      // Therefore, the decision is made after one beat is delayed to avoid false reporting of normal ending as "abnormal fragmentation exit".
      Future<void>.delayed(Duration.zero, () {
        if (!failed && terminalCount < shardCount) {
          fail(
            StateError(
              'A batch encryption/decryption shard exited abnormally (received $terminalCount / '
              '$shardCount completion signals)',
            ),
            StackTrace.current,
          );
        }
      });
    });

    try {
      for (var s = 0; s < shardCount; s++) {
        final isolate = await Isolate.spawn(
          _shardEntry,
          <String, Object?>{
            'reply': msgPort.sendPort,
            'shard': s,
            'dataKey': dataKey,
            'encrypting': encrypting,
            'jobs': shards[s].map(_encodeJob).toList(growable: false),
          },
          onExit: exitPort.sendPort,
          errorsAreFatal: true,
        );
        isolates.add(isolate);
      }
      spawnDone = true;
      maybeCompleteExits();
      await done.future;
    } catch (e, st) {
      // Do not rethrow directly in the catch: the worker must be stopped first before the residue can be safely cleaned up.
      if (!failed) {
        failed = true;
        failure = e;
        failureStack = st;
      }
    } finally {
      // ⚠️ Must be `beforeNextEvent` (`immediate` cannot be used):
      // `immediate` will interrupt the worker in the middle of `writeFromSync` and kill the isolate
      // **Does not release the file handle** ⇒ There remains an `*.zencrypt_tmp` that cannot be deleted
      // (Probe `.local/probe_kill_delete.dart` actual measurement: isolate has exited,
      // `deleteSync` still reports Windows share conflict OS Error 32).
      // `beforeNextEvent` In conjunction with "One assignment per assignment" in `_shardEntry`, the
      // **The current job ends normally** (tmp is renamed to product) and then exits, leaving no dirty files on the disk.
      for (final isolate in isolates) {
        isolate.kill(priority: Isolate.beforeNextEvent);
      }
      // You still have to wait for the shard to actually exit: otherwise the cleanup will compete with the "final write of the last job".
      spawnDone = true;
      maybeCompleteExits();
      await allExited.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () {},
      );
      msgPort.close();
      exitPort.close();
      // Invariant: Collect done of all shards ⇒ Each shard has finished sending its own job event first
      // (Messages from the same sender are in order), so the number of completed jobs must be equal to the total number.
      assert(failed || jobDoneCount == jobs.length);
    }

    final err = failure;
    if (err != null) {
      _discardTmpFiles(jobs);
      Error.throwWithStackTrace(err, failureStack ?? StackTrace.current);
    }
  }

  /// Clean up the `*.zencrypt_tmp` left by unfinished jobs (**cover**, not the main path).
  ///
  /// This is a no-op under the normal failure path: `beforeNextEvent` will let the worker end the
  /// current job normally (rename tmp to product/delete itself on failure), and the tmp that has
  /// completed the job has also been renamed into product. It is left to cover extreme situations
  /// (such as kill and job completion).
  ///
  /// Only delete tmp: the source file does not touch the completed product. Deletion failures
  /// (inevitable when the Windows handle is not released) are only skipped and never mask the
  /// original exception.
  static void _discardTmpFiles(List<CryptBatchJob> jobs) {
    for (final job in jobs) {
      try {
        final tmp = File(job.tmpPath);
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {
        // Best effort: cleanup failure cannot mask the original exception
      }
    }
  }

  // ------------------------------------------------------------------
  // Sequential rollback (small batch/single core/test)
  // ------------------------------------------------------------------

  static void _runSequential({
    required Uint8List dataKey,
    required List<CryptBatchJob> jobs,
    required bool encrypting,
    required int totalBytes,
    void Function(int bytes, int total)? onBytes,
    void Function()? onJobDone,
  }) {
    var doneBytes = 0;
    for (final job in jobs) {
      // ⚠️`_processJobSync`'s onBytes returns **single block increment**, which must be accumulated by itself.
      // The cumulative value of this job. Directly writing `doneBytes + delta` will result in "the last block of the file is not full"
      // When a smaller number is obtained than the last time - the progress bar will jump back visibly.
      var jobDone = 0;
      _processJobSync(
        dataKey: dataKey,
        encrypting: encrypting,
        job: job,
        onBytes: (delta) {
          jobDone += delta;
          final global = doneBytes + jobDone;
          onBytes?.call(global > totalBytes ? totalBytes : global, totalBytes);
        },
      );
      doneBytes += job.readBytes;
      onJobDone?.call();
    }
  }

  // ------------------------------------------------------------------
  // isolate side
  // ------------------------------------------------------------------

  /// Isolate entry: Process the jobs of this shard sequentially and return the accumulated bytes
  /// block by block.
  ///
  /// ⚠️ Every time a job is completed, the event loop must be **given up** (the one at the end `Future.delayed`).
  /// This is not a performance consideration, but a safe landing point for the failed path:
  /// - Without this await, the entire shard is a continuous synchronous execution, `Isolate.kill` until
  /// It will only take effect after all the jobs have been run (the actual probe `beforeNextEvent` did not stop for 8 seconds, the file
  /// keeps rising);
  /// - Using `Isolate.immediate` instead will interrupt the process in `writeFromSync`.
  /// **The file handle will not be released** (Probe actual measurement: isolate has exited, but the temporary file is deleted.
  /// Windows sharing conflict OS Error 32) ⇒ There is a `*.zencrypt_tmp` that cannot be deleted.
  ///
  /// With this landing point, the main isolate can use `beforeNextEvent` to make **the current job
  /// end normally** (tmp is closed → renamed to a product, or cleans up on its own if it fails), no
  /// dirty files remain, and the waiting time is only limited by the upper limit of one file.
  static Future<void> _shardEntry(Map<String, Object?> args) async {
    final reply = args['reply'] as SendPort;
    final shard = args['shard'] as int;
    final dataKey = args['dataKey'] as Uint8List;
    final encrypting = args['encrypting'] as bool;
    final rawJobs = (args['jobs'] as List).cast<Map>();

    var shardBytes = 0;
    try {
      for (final raw in rawJobs) {
        final job = _decodeJob(raw);
        _processJobSync(
          dataKey: dataKey,
          encrypting: encrypting,
          job: job,
          onBytes: (local) {
            shardBytes += local;
            reply.send(<String, Object?>{'shard': shard, 'bytes': shardBytes});
          },
        );
        reply.send(<String, Object?>{'shard': shard, 'job': true});
        await Future<void>.delayed(Duration.zero);
      }
      reply.send(<String, Object?>{'shard': shard, 'done': true});
    } catch (e, st) {
      reply.send(<String, Object?>{
        'shard': shard,
        'error': '$e',
        'stack': '$st',
      });
    }
  }

  /// Process a single job (**synchronous** I/O, shared by workers with sequential fallback).
  ///
  /// [onBytes] returns the **single block increment** (not the cumulative value), and the caller is
  /// responsible for the accumulation - be careful with this contract: the last block of the file
  /// is usually not full, and using the increment as a cumulative value will slow down the
  /// progress.
  static void _processJobSync({
    required Uint8List dataKey,
    required bool encrypting,
    required CryptBatchJob job,
    required void Function(int delta) onBytes,
  }) {
    final encrypter = encrypting
        ? RcloneStreamEncrypter(dataKey: dataKey)
        : null;
    final decrypter = encrypting
        ? null
        : RcloneStreamDecrypter(dataKey: dataKey);

    final tmpFile = File(job.tmpPath);
    RandomAccessFile? sink;
    RandomAccessFile? source;
    try {
      sink = tmpFile.openSync(mode: FileMode.write);
      source = File(job.srcPath).openSync();

      // The buffer converges according to the job size: "a large number of small files" are common in a batch.
      // If a brainless allocation of 1 MiB occurs, 1000 small files is 1000 allocations of 1 MiB (GC pressure).
      final bufSize = math.min(
        readChunkSize,
        math.max(64 * 1024, job.readBytes),
      );
      final buf = Uint8List(bufSize);
      var read = 0;
      while ((read = source.readIntoSync(buf)) > 0) {
        final chunk = read == buf.length
            ? buf
            : Uint8List.sublistView(buf, 0, read);
        final out = encrypter != null
            ? encrypter.process(chunk)
            : decrypter!.process(chunk);
        if (out.isNotEmpty) sink.writeFromSync(out);
        onBytes(read);
      }

      final tail = encrypter != null ? encrypter.finish() : decrypter!.finish();
      if (tail.isNotEmpty) sink.writeFromSync(tail);

      source.closeSync();
      source = null;
      sink.closeSync();
      sink = null;

      tmpFile.setLastModifiedSync(
        DateTime.fromMillisecondsSinceEpoch(job.modifiedMs),
      );

      // Atomic replacement: delete the source first, then change the name (verbatim consistent with CryptOperations)
      File(job.srcPath).deleteSync();
      tmpFile.renameSync(job.targetPath);
    } catch (_) {
      try {
        source?.closeSync();
      } catch (_) {}
      try {
        sink?.closeSync();
      } catch (_) {}
      // On failure, only temporary files are cleaned up, and the source files remain intact.
      try {
        if (tmpFile.existsSync()) tmpFile.deleteSync();
      } catch (_) {}
      rethrow;
    }
  }

  // ------------------------------------------------------------------
  // Fragmentation and encoding and decoding
  // ------------------------------------------------------------------

  /// Greedy sharding by volume: Jobs are sent to the shard with the smallest current accumulated
  /// bytes in descending order of size.
  static List<List<CryptBatchJob>> _partition(
    List<CryptBatchJob> jobs,
    int shardCount,
  ) {
    final shards = List.generate(shardCount, (_) => <CryptBatchJob>[]);
    final loads = List<int>.filled(shardCount, 0);

    final order = List<int>.generate(jobs.length, (i) => i)
      ..sort((a, b) => jobs[b].readBytes.compareTo(jobs[a].readBytes));

    for (final i in order) {
      var lightest = 0;
      for (var s = 1; s < shardCount; s++) {
        if (loads[s] < loads[lightest]) lightest = s;
      }
      shards[lightest].add(jobs[i]);
      loads[lightest] += jobs[i].readBytes;
    }
    return shards;
  }

  static Map<String, Object?> _encodeJob(CryptBatchJob job) =>
      <String, Object?>{
        'src': job.srcPath,
        'target': job.targetPath,
        'tmp': job.tmpPath,
        'bytes': job.readBytes,
        'mtime': job.modifiedMs,
      };

  static CryptBatchJob _decodeJob(Map raw) => CryptBatchJob(
    srcPath: raw['src'] as String,
    targetPath: raw['target'] as String,
    tmpPath: raw['tmp'] as String,
    readBytes: raw['bytes'] as int,
    modifiedMs: raw['mtime'] as int,
  );
}
