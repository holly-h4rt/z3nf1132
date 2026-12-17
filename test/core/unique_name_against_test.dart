import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/core/utils.dart';

/// `uniqueNameAgainst` is the naming function shared by local/remote paste links "Keep
/// Both/Rename".
///
/// The remote target cannot be detected by "whether the path exists" (one request per file is too
/// expensive), and can only be judged by the name set in the target directory list - so the
/// boundaries here (extensions, directories without extensions, leading dot hidden files,
/// multi-level increments) directly determine whether remote paste will overwrite the user's files.
void main() {
  group('uniqueNameAgainst (target directory duplicate name)', () {
    test('No conflict → return as is (no needless name change)', () {
      expect(uniqueNameAgainst({'a.txt', 'b.txt'}, 'c.txt'), 'c.txt');
      expect(uniqueNameAgainst(<String>{}, 'c.txt'), 'c.txt');
    });

    test('Conflict → append (1), (2)..., parentheses are inserted before the extension', () {
      expect(uniqueNameAgainst({'a.txt'}, 'a.txt'), 'a (1).txt');
      expect(uniqueNameAgainst({'a.txt', 'a (1).txt'}, 'a.txt'), 'a (2).txt');
      expect(
        uniqueNameAgainst({'a.txt', 'a (1).txt', 'a (2).txt'}, 'a.txt'),
        'a (3).txt',
      );
    });

    test('Directory without extension → append directly (n)', () {
      expect(uniqueNameAgainst({'Movies'}, 'Movies'), 'Movies (1)');
      expect(
        uniqueNameAgainst({'Movies', 'Movies (1)'}, 'Movies'),
        'Movies (2)',
      );
    });

    test('File names with multiple suffixes are only processed according to the last extension', () {
      expect(
        uniqueNameAgainst({'app-arm64-v8a-release.apk'}, 'app-arm64-v8a-release.apk'),
        'app-arm64-v8a-release (1).apk',
      );
      expect(
        uniqueNameAgainst({'a.tar.gz'}, 'a.tar.gz'),
        'a.tar (1).gz',
      );
    });

    test('Hidden files with leading dots are treated as "no extension"', () {
      expect(uniqueNameAgainst({'.nomedia'}, '.nomedia'), '.nomedia (1)');
    });

    test('Only "dot" or names ending in dot will not produce an empty base', () {
      expect(uniqueNameAgainst({'..'}, '..'), '.. (1)');
      expect(uniqueNameAgainst({'x.'}, 'x.'), 'x. (1)');
    });

    test('Leave the spaces/Chinese/emoji in the name as they are.', () {
      expect(
        uniqueNameAgainst({'my photo 🎉.jpg'}, 'my photo 🎉.jpg'),
        'my photo 🎉 (1).jpg',
      );
    });

    test('Different case names are considered different names (most remote servers are case-sensitive)', () {
      expect(uniqueNameAgainst({'A.txt'}, 'a.txt'), 'a.txt');
    });
  });
}
