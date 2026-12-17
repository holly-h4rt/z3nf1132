import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/core/utils.dart';

/// Older BigInt implementation (v3.8.3 and earlier), used as a baseline for semantic comparison.
int _legacyCompareNatural(String a, String b) {
  int i = 0;
  int j = 0;
  final aLower = a.toLowerCase();
  final bLower = b.toLowerCase();
  bool isDigit(int c) => c >= 48 && c <= 57;

  while (i < aLower.length && j < bLower.length) {
    final charA = aLower.codeUnitAt(i);
    final charB = bLower.codeUnitAt(j);
    if (isDigit(charA) && isDigit(charB)) {
      final startA = i;
      while (i < aLower.length && isDigit(aLower.codeUnitAt(i))) {
        i++;
      }
      final startB = j;
      while (j < bLower.length && isDigit(bLower.codeUnitAt(j))) {
        j++;
      }
      final subA = aLower.substring(startA, i);
      final subB = bLower.substring(startB, j);
      final numA = BigInt.tryParse(subA);
      final numB = BigInt.tryParse(subB);
      if (numA != null && numB != null) {
        final cmp = numA.compareTo(numB);
        if (cmp != 0) return cmp;
        if (subA.length != subB.length) {
          return subA.length.compareTo(subB.length);
        }
      } else {
        final cmp = subA.compareTo(subB);
        if (cmp != 0) return cmp;
      }
    } else {
      if (charA != charB) return charA.compareTo(charB);
      i++;
      j++;
    }
  }
  if (i < aLower.length) return 1;
  if (j < bLower.length) return -1;
  return a.compareTo(b);
}

int _sign(int x) => x == 0 ? 0 : (x > 0 ? 1 : -1);

void main() {
  group('compareNatural has consistent semantics with the old BigInt implementation', () {
    const edgeCases = <String>[
      '', 'a', 'A', 'a1', 'a01', 'a001', 'a1b', 'a01b',
      'file2.txt', 'file10.txt', 'file0002.txt', 'file02.txt',
      '0', '00', '000', '1', '01', '9', '10', '0009', '0010',
      'IMG_0001.JPG', 'img_1.jpg', 'IMG_2.jpg', 'img_0002.JPG',
      'v1.2.10', 'v1.2.9', 'v1.10.0', 'v1.9.0',
      'Ep2', 'Ep10', 'Ep02', ' Track 3', 'track 03',
      '123456789012345678901234567890', '123456789012345678901234567891',
      '99999999999999999999', '100000000000000000000',
      'a0b0', 'a00b00', 'x', 'X1', 'x1', 'x01',
    ];

    test('Fixed boundary use cases shot in pairs', () {
      for (final a in edgeCases) {
        for (final b in edgeCases) {
          expect(
            _sign(FileUtils.compareNatural(a, b)),
            _sign(_legacyCompareNatural(a, b)),
            reason: 'compareNatural("$a", "$b")',
          );
          expect(
            _sign(FileUtils.compareNaturalLower(
                a, b, a.toLowerCase(), b.toLowerCase())),
            _sign(_legacyCompareNatural(a, b)),
            reason: 'compareNaturalLower("$a", "$b")',
          );
        }
      }
    });

    test('Random string matching (including numeric fields/leading zeros/mixed case and numeric)', () {
      final rng = Random(20261126);
      const alphabet = 'abcXYZ0123456789 ._-Ep';
      String randStr() {
        final len = rng.nextInt(14);
        return String.fromCharCodes(Iterable.generate(
            len, (_) => alphabet.codeUnitAt(rng.nextInt(alphabet.length))));
      }

      for (var n = 0; n < 20000; n++) {
        final a = randStr();
        final b = randStr();
        expect(
          _sign(FileUtils.compareNatural(a, b)),
          _sign(_legacyCompareNatural(a, b)),
          reason: 'compareNatural("$a", "$b")',
        );
      }
    });

    test('Sorting results are consistent with the old implementation (large lists)', () {
      final rng = Random(42);
      final names = List.generate(3000, (i) {
        final prefix = ['IMG_', 'file', 'Track ', 'Ep'][rng.nextInt(4)];
        final num = rng.nextInt(10000).toString().padLeft(rng.nextInt(6), '0');
        final suffix = ['.jpg', '.txt', '', '.MP4'][rng.nextInt(4)];
        return '$prefix$num$suffix';
      });
      final actual = [...names]..sort(FileUtils.compareNatural);
      final expected = [...names]..sort(_legacyCompareNatural);
      expect(actual, expected);
    });
  });
}