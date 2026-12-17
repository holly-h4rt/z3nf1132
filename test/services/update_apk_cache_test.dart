import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/services/update_apk_cache.dart';

/// Regression testing: Automatically downloaded update installation packages cannot be accumulated
/// indefinitely.
///
/// Background: When the user clicks "Download and Install" on the "Version Update" page, APK falls
/// into the app's private cache (`getTemporaryDirectory()`, that is, `/data/user/0/<pkg>/cache`).
/// After downloading and handing it over to the system installer, the application cannot get a
/// response of "whether it is installed or not", so **no one ever deletes it** - every time it is
/// updated, there is an additional file of more than ten MB, and after several times, the
/// application cache becomes larger and larger.
///
/// So here are three things nailed down:
/// 1. Expired old packages will be cleared, and only the batch named by you will be cleared (other caches/user files are not allowed to be touched);
/// 2. Never delete the files you are currently using (`keepPath`) and those you just downloaded - deleting them will cause the installation to fail;
/// 3. Semi-finished products left behind by failed downloads can be deleted immediately.
void main() {
  late Directory tmp;

  File write(String name, {DateTime? modified}) {
    final f = File(p.join(tmp.path, name));
    f.writeAsStringSync('x' * 64);
    if (modified != null) f.setLastModifiedSync(modified);
    return f;
  }

  DateTime daysAgo(int d) => DateTime.now().subtract(Duration(days: d));

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('zf_update_apk_');
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('Expired update packages are cleared, and the newly downloaded ones are retained (it will be too early in the morning to be read by the system installer)', () async {
    final old = write('${UpdateApkCache.prefix}3.4.0.apk',
        modified: daysAgo(3));
    final fresh = write('${UpdateApkCache.prefix}3.4.1.apk');

    final deleted = await UpdateApkCache.sweep(dirPathOverride: tmp.path);

    expect(old.existsSync(), isFalse, reason: 'Old packages from 3 days ago must be cleared');
    expect(fresh.existsSync(), isTrue, reason: 'The package just downloaded is still being read by the installer and cannot be deleted.');
    expect(deleted, 1);
  });

  test('The file specified by keepPath will not be deleted no matter how old it is (the one to be used this time)', () async {
    final keep =
        write('${UpdateApkCache.prefix}3.4.1.apk', modified: daysAgo(9));
    final other =
        write('${UpdateApkCache.prefix}3.3.9.apk', modified: daysAgo(9));

    await UpdateApkCache.sweep(keepPath: keep.path, dirPathOverride: tmp.path);

    expect(keep.existsSync(), isTrue, reason: 'This download target cannot be deleted by your own cleaning');
    expect(other.existsSync(), isFalse);
  });

  test('Only clear the batch named by yourself: caches elsewhere/user\'s own apk will not be touched.', () async {
    final foreign = <File>[
      write('media_meta_cache.json', modified: daysAgo(30)),
      write('some_thumb.thumb', modified: daysAgo(30)),
      write('Z3nF113_update_3.4.0.apk.bak', modified: daysAgo(30)),
      write('my_own_backup.apk', modified: daysAgo(30)),
    ];
    Directory(p.join(tmp.path, 'sub')).createSync(recursive: true);
    write(p.join('sub', '${UpdateApkCache.prefix}1.0.0.apk'),
        modified: daysAgo(30));

    await UpdateApkCache.sweep(dirPathOverride: tmp.path);

    for (final f in foreign) {
      expect(f.existsSync(), isTrue,
          reason: '${p.basename(f.path)} is not included in the update package cache and must not be accidentally deleted.');
    }
    expect(File(p.join(tmp.path, 'sub', '${UpdateApkCache.prefix}1.0.0.apk'))
        .existsSync(), isTrue, reason: 'Only scan the top level, do not drill down to sub-directories');
  });

  test('Download failed: discard can delete your own semi-finished products, and does not delete other people\'s files beyond your authority.', () async {
    final partial = write('${UpdateApkCache.prefix}3.4.1.apk');
    final mine = write('my_own_backup.apk');

    await UpdateApkCache.discard(partial.path);
    await UpdateApkCache.discard(mine.path); // Paths named outside of this class must be ignored
    await UpdateApkCache.discard(p.join(tmp.path, 'never_existed.apk'));

    expect(partial.existsSync(), isFalse, reason: 'Keeping semi-finished products will only take up space');
    expect(mine.existsSync(), isTrue, reason: 'User’s own apk is not allowed to be deleted');
  });

  test('If the directory does not exist, it returns 0 and does not throw it (cleanup failure should not become a new crash source)', () async {
    expect(
      await UpdateApkCache.sweep(
          dirPathOverride: p.join(tmp.path, 'not-exists')),
      0,
    );
  });

  test('The target file naming rules and identification rules must be consistent (able to download = capable of clearing)', () async {
    final f = await UpdateApkCache.targetFile(
      '3.4.1',
      dirPathOverride: tmp.path,
    );
    expect(p.basename(f.path), '${UpdateApkCache.prefix}3.4.1.apk');
    expect(p.dirname(f.path), tmp.path);
    expect(UpdateApkCache.isUpdateApk(f.path), isTrue);

    // The prefix must be consistent with the historical version, otherwise the old packages that have accumulated on the user's machine cannot be cleared.
    expect(UpdateApkCache.prefix, 'Z3nF113_update_');
    expect(UpdateApkCache.retention, const Duration(hours: 24));
  });
}
