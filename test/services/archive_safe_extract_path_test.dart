/// Return of compressed package entry path security verification (Zip Slip).
///
/// The old implementation directly `p.join(destinationDir, entry.name)`: `../` in the entry name or
/// an absolute path will write the file outside the target directory. The new implementation
/// requires that all entry names go through [ArchiveService.safeExtractPath], this test pins the
/// classic bypass sample and must be rejected.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/services/archive_service.dart';

void main() {
  const root = '/storage/emulated/0/Download';
  String expected(String rel) => p.normalize(p.absolute(p.join(root, rel)));

  test('Common paths within the root are allowed to pass', () {
    expect(ArchiveService.safeExtractPath(root, 'a/b/c.txt'), expected('a/b/c.txt'));
    expect(ArchiveService.safeExtractPath(root, 'folder/'), expected('folder'));
    expect(ArchiveService.safeExtractPath(root, './a/b.txt'), expected('a/b.txt'));
    expect(ArchiveService.safeExtractPath(root, 'a//b.txt'), expected('a/b.txt'));
  });

  test('Classic Zip Slip Samples All Rejected', () {
    expect(ArchiveService.safeExtractPath(root, '../evil.txt'), isNull);
    expect(ArchiveService.safeExtractPath(root, '../../evil.txt'), isNull);
    expect(ArchiveService.safeExtractPath(root, 'a/../../evil.txt'), isNull);
    expect(ArchiveService.safeExtractPath(root, 'a/../b.txt'), isNull,
        reason: 'Reject even if still within the root after normalization to avoid symbolic link race conditions');
    expect(ArchiveService.safeExtractPath(root, '..'), isNull);
    expect(ArchiveService.safeExtractPath(root, 'a/..'), isNull);
  });

  test('Absolute paths are confused with backslash rejections', () {
    expect(ArchiveService.safeExtractPath(root, '/etc/passwd'), isNull);
    expect(ArchiveService.safeExtractPath(root, '//server/share/evil'), isNull);
    expect(ArchiveService.safeExtractPath(root, r'..\..\evil.txt'), isNull);
    expect(ArchiveService.safeExtractPath(root, r'a\..\b.txt'), isNull);
  });

  test('Empty name and NUL reject', () {
    expect(ArchiveService.safeExtractPath(root, ''), isNull);
    expect(ArchiveService.safeExtractPath(root, 'a\u0000b'), isNull);
  });

  test('Root directory empty operation entry identification', () {
    expect(ArchiveService.isNoopExtractEntry(''), isTrue);
    expect(ArchiveService.isNoopExtractEntry('.'), isTrue);
    expect(ArchiveService.isNoopExtractEntry('./'), isTrue);
    expect(ArchiveService.isNoopExtractEntry('/'), isTrue);
    expect(ArchiveService.isNoopExtractEntry('./a'), isFalse);
    expect(ArchiveService.isNoopExtractEntry('a/..'), isFalse);
  });

  test('Windows drive letter is only rejected on Windows', () {
    if (Platform.isWindows) {
      expect(ArchiveService.safeExtractPath(root, r'C:\evil.txt'), isNull);
      expect(ArchiveService.safeExtractPath(root, 'C:/evil.txt'), isNull);
    } else {
      // POSIX on `C:` is a legal file name and should not be accidentally killed.
      expect(
        ArchiveService.safeExtractPath(root, 'C:evil.txt'),
        expected('C:evil.txt'),
      );
    }
  });
}
