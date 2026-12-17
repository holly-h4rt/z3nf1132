import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/restricted_dir_parser.dart';

/// Parsing logic for restricted directory (Android/data, Android/obb) column directory output.
///
/// This layer of logic directly determines "whether to display the content of the root / Shizuku
/// column restricted directory": the shell output will be mixed into stderr due to ROM differences,
/// and the format will also be different (find+stat / ls -la). If the parsing is too loose, the
/// error text will be regarded as a file, and if the parsing is too strict, the legal entries will
/// be discarded.
void main() {
  group('FUSE Path conversion', () {
    test('The Android area path can be restored to its original state after being transferred to the bottom layer.', () {
      const visible = '/storage/emulated/0/Android/data/com.tencent.mm';
      final raw = toFuseBypassPath(visible);
      expect(raw, '/data/media/0/Android/data/com.tencent.mm');
      expect(fromFuseBypassPath(raw), visible);
    });

    test('Non-Android paths are not converted (to avoid underlying paths that do not exist in the manufacturing system)', () {
      expect(toFuseBypassPath('/storage/emulated/0/Download'),
          '/storage/emulated/0/Download');
      // The Android directory itself is not redirected: only data/obb needs to be bypassed FUSE.
      expect(toFuseBypassPath('/storage/emulated/0/Android'),
          '/storage/emulated/0/Android');
      expect(fromFuseBypassPath('/data/media/0/Download'),
          '/data/media/0/Download');
    });

    test('Repeating slashes are normalized', () {
      expect(toFuseBypassPath('/storage/emulated/0//Android//data'),
          '/data/media/0/Android/data');
    });
  });

  group('parseStatPipeLines (find + stat main link)', () {
    test('Parse type/size/time/path four segments', () {
      const out = 'directory|4096|1700000000|/data/media/0/Android/data/com.tencent.mm\n'
          'regular file|123|1700000100|/data/media/0/Android/data/note.txt\n';
      final items = parseStatPipeLines(out, showHiddenFiles: false);

      expect(items.length, 2);
      expect(items[0].name, 'com.tencent.mm');
      expect(items[0].isDirectory, isTrue);
      expect(items[0].path, '/storage/emulated/0/Android/data/com.tencent.mm');
      expect(items[0].size, 4096);
      expect(items[1].name, 'note.txt');
      expect(items[1].isDirectory, isFalse);
      expect(items[1].size, 123);
    });

    test('Filter out the mixed stderr (no longer required after 2>/dev/null)', () {
      const out = 'find: /data/media/0/Android/data: Permission denied\n'
          'stat: not found\n'
          'directory|4096|1700000000|/data/media/0/Android/data/com.a\n';
      final items = parseStatPipeLines(out, showHiddenFiles: false);
      expect(items.length, 1);
      expect(items[0].name, 'com.a');
    });

    test('Rows with non-numeric fields are discarded', () {
      const out = 'directory|abc|1700000000|/data/media/0/Android/data/x\n'
          'directory|4096|xyz|/data/media/0/Android/data/y\n';
      expect(parseStatPipeLines(out, showHiddenFiles: false), isEmpty);
    });

    test('Vertical bars in file names are not truncated', () {
      const out = 'regular file|10|1700000000|/data/media/0/Android/data/a|b.txt\n';
      final items = parseStatPipeLines(out, showHiddenFiles: false);
      expect(items.length, 1);
      expect(items[0].name, 'a|b.txt');
    });

    test('Filter hidden files by switch', () {
      const out = 'regular file|1|1700000000|/data/media/0/Android/data/.nomedia\n';
      expect(parseStatPipeLines(out, showHiddenFiles: false), isEmpty);
      expect(parseStatPipeLines(out, showHiddenFiles: true).length, 1);
    });

    test('Empty output vs. pure blank return empty table', () {
      expect(parseStatPipeLines('', showHiddenFiles: false), isEmpty);
      expect(parseStatPipeLines('\n\n  \n', showHiddenFiles: false), isEmpty);
    });
  });

  group('parseLsLongOutput (recovery when find is not available)', () {
    const dir = '/data/media/0/Android/data';

    test('Parse the yyyy-MM-dd HH:mm format of toybox ls -la', () {
      const out = 'total 24\n'
          'drwxrwx--x  3 u0_a123 u0_a123 4096 2024-01-02 12:34 com.tencent.mm\n'
          '-rw-r--r--  1 u0_a123 u0_a123  123 2024-01-02 12:34 note.txt\n';
      final items = parseLsLongOutput(out, dir: dir, showHiddenFiles: false);

      expect(items.length, 2);
      expect(items[0].name, 'com.tencent.mm');
      expect(items[0].isDirectory, isTrue);
      expect(items[0].path, '/storage/emulated/0/Android/data/com.tencent.mm');
      expect(items[0].size, 4096);
      expect(items[0].modified.year, 2024);
      expect(items[0].modified.month, 1);
      expect(items[1].name, 'note.txt');
      expect(items[1].isDirectory, isFalse);
    });

    test('Analyze Mon DD HH:mm (current year) and Mon DD YYYY', () {
      const out = '-rw-r--r-- 1 u0_a1 u0_a1 5 Jan  2 12:34 a.txt\n'
          '-rw-r--r-- 1 u0_a1 u0_a1 5 Jan  2  2023 b.txt\n';
      final items = parseLsLongOutput(out, dir: dir, showHiddenFiles: false);
      expect(items.length, 2);
      expect(items[1].modified.year, 2023);
      expect(items[1].modified.month, 1);
    });

    test('Symbolic links take the link name and are not treated as directories.', () {
      const out = 'lrwxrwxrwx 1 root root 10 2024-01-02 12:34 link -> /data/x\n';
      final items = parseLsLongOutput(out, dir: dir, showHiddenFiles: false);
      expect(items.length, 1);
      expect(items[0].name, 'link');
      expect(items[0].isDirectory, isFalse);
    });

    test('Skip total,.,.. and non-ls lines', () {
      const out = 'total 8\n'
          'drwxrwx--x 2 root root 4096 2024-01-02 12:34 .\n'
          'drwxrwx--x 2 root root 4096 2024-01-02 12:34 ..\n'
          'garbage line\n';
      expect(parseLsLongOutput(out, dir: dir, showHiddenFiles: false), isEmpty);
    });

    test('Permission string with ACL mark (+) can also be parsed', () {
      const out = 'drwxr-xr-x+ 2 u0_a1 u0_a1 4096 2024-01-02 12:34 com.a\n';
      final items = parseLsLongOutput(out, dir: dir, showHiddenFiles: false);
      expect(items.length, 1);
      expect(items[0].name, 'com.a');
    });

    test('When the directory parameter ends with a slash, the concatenation does not produce a double slash.', () {
      const out = '-rw-r--r-- 1 u0_a1 u0_a1 5 2024-01-02 12:34 a.txt\n';
      final items = parseLsLongOutput(out,
          dir: '/data/media/0/Android/data/', showHiddenFiles: false);
      expect(items[0].path, '/storage/emulated/0/Android/data/a.txt');
    });

    test('Filter hidden files by switch', () {
      const out = '-rw-r--r-- 1 u0_a1 u0_a1 5 2024-01-02 12:34 .nomedia\n';
      expect(parseLsLongOutput(out, dir: dir, showHiddenFiles: false), isEmpty);
      expect(parseLsLongOutput(out, dir: dir, showHiddenFiles: true).length, 1);
    });

    test('File names with spaces are kept intact', () {
      const out = '-rw-r--r-- 1 u0_a1 u0_a1 5 2024-01-02 12:34 my file.txt\n';
      final items = parseLsLongOutput(out, dir: dir, showHiddenFiles: false);
      expect(items.length, 1);
      expect(items[0].name, 'my file.txt');
    });
  });

  // ── System root directory `/` ─────────────────────────────────────────────────
  //
  // Background (real feedback): After root/Shizuku authorization, the "system root directory" is blank when opened.
  // The root cause is not permissions: listFiles passes **empty prefix** to `/` (history `for f in /*` requires it),
  // And find/ls will report an error directly if it gets an empty string (`find: '': No such file or directory`).
  // All three strategies have no output → silently return an empty list. The upstream NFile still uses glob writing, so it is normal.
  group('shellListDirArg (root directory empty prefix restoration)', () {
    test('The empty prefix is restored to / (otherwise find "" will directly report an error)', () {
      expect(shellListDirArg(''), '/');
      expect(shellListDirArg('   '), '/');
    });

    test('Remains unchanged if already a / or normal directory', () {
      expect(shellListDirArg('/'), '/');
      expect(shellListDirArg('/storage/emulated/0'), '/storage/emulated/0');
      expect(shellListDirArg('/data/media/0/Android/data'),
          '/data/media/0/Android/data');
    });
  });

  group('System root directory entry parsing', () {
    test('stat output of find /: path is /xxx, and /data is recognized as a directory', () {
      const out = 'directory|4096|1700000000|/system\n'
          'directory|4096|1700000000|/data\n'
          'directory|0|1700000000|/vendor\n'
          'regular file|1|1700000000|/default.prop\n';
      final items = parseStatPipeLines(out, showHiddenFiles: false);
      expect(items.length, 4);
      expect(items[0].path, '/system');
      expect(items[0].name, 'system');
      expect(items[0].isDirectory, isTrue);
      // /data must be left as is: accessing it is determined by isRestrictedPath to take the restricted branch.
      expect(items[1].path, '/data');
      expect(items[3].name, 'default.prop');
    });

    test('ls -la / Troubleshooting: Do not generate //system double slashes', () {
      const out = 'total 8\n'
          'drwxr-xr-x  20 root root 4096 2024-01-02 12:34 system\n'
          'drwxrwx--x   2 root root 4096 2024-01-02 12:34 data\n';
      final items = parseLsLongOutput(out, dir: '/', showHiddenFiles: false);
      expect(items.length, 2);
      expect(items[0].path, '/system');
      expect(items[0].name, 'system');
      expect(items[1].path, '/data');
    });

    test('Historical calls also get /xxx when passing in an empty prefix.', () {
      const out = 'drwxr-xr-x 20 root root 4096 2024-01-02 12:34 system\n';
      final items = parseLsLongOutput(out, dir: '', showHiddenFiles: false);
      expect(items.single.path, '/system');
    });

    test('Symbolic links under the root directory (such as /sdcard) are treated as non-directories', () {
      const out = 'lrwxrwxrwx 1 root root 21 2024-01-02 12:34 sdcard -> /storage/self/primary\n';
      final items = parseLsLongOutput(out, dir: '/', showHiddenFiles: false);
      expect(items.single.name, 'sdcard');
      expect(items.single.isDirectory, isFalse);
    });
  });
}
