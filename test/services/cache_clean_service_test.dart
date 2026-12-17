import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/services/cache_clean_service.dart';

/// Regression testing: Cache cleaning** can only clear the cache**.
///
/// Background (2026-09-25 real incident): The scope of cleanup was "Delete all except `Backups`".
/// `crash/` (crash report) has been deleted along with `webdav_debug.log`. There are two consequences, both of which are used by users
/// Hit directly:
/// 1. "Cannot get report after crash" - the report was imported into the public directory and then deleted by the same session cleanup;
/// 2. "Every time it is started, it prompts the last abnormal exit" - the criterion is "the number of new copies this time". Once the report is deleted,
/// The next time it is started, the same report will be re-exported and judged as new again.
///
/// Therefore, here is the nail: **No entry in the reserved list can be missing**, and the deleted
/// items must be cached.
void main() {
  late Directory tmp;

  File write(String relative, [String content = 'x']) {
    final f = File(p.join(tmp.path, relative));
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(content);
    return f;
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('zf_cache_clean_');
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('Diagnostic data and user data must be retained as is', () {
    final keep = <File>[
      write('crash/exit_1700000000000_4.txt', 'crash report'),
      write('crash/java_crash_1700000000001.txt', 'java crash'),
      write('Backups/Settings/x.json', '{}'),
      write('Receive/from-peer.bin', 'data'),
      write('webdav_debug.log', 'log line'),
    ];
    // Putting a real cache in the same batch can verify "keep what should be saved and delete what should be deleted" at the same time.
    final cache = write('cache/streaming/a.tmp');

    final deleted = CacheCleanService.wipeSync(tmp.path);

    for (final f in keep) {
      expect(f.existsSync(), isTrue, reason: '${f.path} must not be deleted by cache cleaning');
    }
    expect(cache.existsSync(), isFalse, reason: 'It\'s the same as cleaning. If you leave the cache alone, it will be clear.');
    expect(keep.first.readAsStringSync(), 'crash report',
        reason: 'Leave the files inside the directory intact as well.');
    expect(deleted, greaterThan(0), reason: 'The cache that should be deleted still needs to be deleted');
  });

  test('The cache directory is cleared, and the necessary running directory is rebuilt after cleaning.', () {
    write('cache/streaming/a.tmp');
    write('cache/streaming/deep/b.tmp');
    write('.remote_cache/thumb.png');
    write('RemoteDecrypted/plain.mp4');
    write('.crypt_tmp/1700000000000/part');
    write('some-remote-file.mkv'); // Download cache in root directory

    CacheCleanService.wipeSync(tmp.path);

    for (final gone in [
      'cache/streaming/a.tmp',
      'cache/streaming/deep/b.tmp',
      '.remote_cache/thumb.png',
      'RemoteDecrypted/plain.mp4',
      '.crypt_tmp/1700000000000/part',
      'some-remote-file.mkv',
    ]) {
      expect(File(p.join(tmp.path, gone)).existsSync(), isFalse,
          reason: '$gone is cache and should be cleared');
    }

    // The running directory must be rebuilt, otherwise the caller will get an exception due to missing directory.
    for (final sub in CacheCleanService.runtimeDirs) {
      expect(Directory(p.join(tmp.path, sub)).existsSync(), isTrue,
          reason: '$sub must be rebuilt');
    }
    expect(File(p.join(tmp.path, '.nomedia', '.nomedia')).existsSync(), isTrue,
        reason: 'The.nomedia tag file must be rebuilt (otherwise the thumbnail cache will be indexed by the media library)');
  });

  test('If the directory does not exist, it returns 0 and does not throw it (if the cleanup fails, it cannot become a new crash source)', () {
    final missing = p.join(tmp.path, 'not-exists');
    expect(CacheCleanService.wipeSync(missing), 0);
  });

  test('Asynchronous wipe also takes effect in isolate (inject directory, does not touch the real machine path)', () async {
    write('cache/streaming/a.tmp');
    final crash = write('crash/exit_1_4.txt', 'keep me');

    await CacheCleanService.wipe(basePathOverride: tmp.path);

    expect(File(p.join(tmp.path, 'cache', 'streaming', 'a.tmp')).existsSync(), isFalse);
    expect(crash.existsSync(), isTrue, reason: 'The retention list must also be followed in isolate');
  });

  test('The default path is the Z3nF113 root directory (the real machine path must not be changed)', () {
    expect(CacheCleanService.basePath, '/storage/emulated/0/Z3nF113');
  });

  test('The retention list must contain diagnostic and user data (to prevent accidental deletion)', () {
    for (final name in ['Backups', 'crash', 'Receive', 'webdav_debug.log']) {
      expect(CacheCleanService.preservedNames, contains(name));
      expect(CacheCleanService.shouldPreserve(name), isTrue);
    }
    expect(CacheCleanService.shouldPreserve('cache'), isFalse);
  });
}
