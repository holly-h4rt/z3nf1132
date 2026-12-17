/// rclone/OpenList Official compatibility regression testing
///
/// All vectors come from rclone v1.75.1 official source code:
/// - `backend/crypt/cipher.go` (constant, EME, PKCS7, key derivation)
/// - `backend/crypt/cipher_test.go` (test vector)
/// - OpenList's crypt driver (`drivers/crypt/driver.go`) directly calls the same implementation,
/// So == interoperates with OpenList via these vectors.
///
/// These are the **gold standard**: failure in any one means rclone/OpenList is no longer
/// compatible.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/crypt/crypt_config.dart';
import 'package:z3nf113/services/crypt/eme.dart';
import 'package:z3nf113/services/crypt/filename_cipher.dart';
import 'package:z3nf113/services/crypt/stream_cipher.dart';

void main() {
  group('AES-256 (FIPS-197 official vector)', () {
    test('Appendix C.3 AES-256 Encryption and Decryption', () {
      final key = _hex(
          '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f');
      final plain = _hex('00112233445566778899aabbccddeeff');
      const expected = '8ea2b7ca516745bfeafc49904b496089';

      final aes = Aes256(key);
      expect(_toHex(aes.encryptBlock(plain)), equals(expected));
      expect(_toHex(aes.decryptBlock(aes.encryptBlock(plain))),
          equals(_toHex(plain)));
    });
  });

  group('File name encryption (rclone TestEncryptSegmentBase32 official vector)', () {
    // rclone: newCipher(NameEncryptionStandard, "", "", true, base32)
    // Empty password → all zeros nameKey(32) and nameTweak(16)
    late FilenameCipher cipher;

    setUp(() {
      cipher = FilenameCipher(
        filenameKey: Uint8List(keyLengthFilename),
        nameTweak: Uint8List(keyLengthNameTweak),
        encryption: FilenameEncryption.standard,
        encoding: FilenameEncoding.base32,
        suffix: '.bin',
      );
    });

    const vectors = {
      '': '',
      '1': 'p0e52nreeaj0a5ea7s64m4j72s',
      '12': 'l42g6771hnv3an9cgc8cr2n1ng',
      '123': 'qgm4avr35m5loi1th53ato71v0',
      '1234': '8ivr2e9plj3c3esisjpdisikos',
      '12345': 'rh9vu63q3o29eqmj4bg6gg7s44',
      '123456': 'bn717l3alepn75b2fb2ejmi4b4',
      '1234567': 'n6bo9jmb1qe3b1ogtj5qkf19k8',
      '12345678': 'u9t24j7uaq94dh5q53m3s4t9ok',
      '123456789': '37hn305g6j12d1g0kkrl7ekbs4',
      '1234567890': 'ot8d91eplaglb62k2b1trm2qv0',
      '12345678901': 'h168vvrgb53qnrtvvmb378qrcs',
      '123456789012': 's3hsdf9e29ithrqbjqu01t8q2s',
      '1234567890123': 'cf3jimlv1q2oc553mv7s3mh3eo',
      '12345678901234': 'moq0uqdlqrblrc5pa5u5c7hq9g',
      '123456789012345': 'eeam3li4rnommi3a762h5n7meg',
      '1234567890123456':
          'mijbj0frqf6ms7frcr6bd9h0env53jv96pjaaoirk7forcgpt70g',
    };

    test('Encryption results are consistent byte-for-byte with rclone', () {
      for (final e in vectors.entries) {
        expect(cipher.encryptDirName(e.key), equals(e.value),
            reason: 'encryptSegment("${e.key}")');
      }
    });

    test('Decryption can restore the original text', () {
      for (final e in vectors.entries) {
        if (e.key.isEmpty) continue;
        expect(cipher.decryptDirName(e.value), equals(e.key),
            reason: 'decryptSegment("${e.value}")');
      }
    });
  });

  group('base32hex encoding (rclone TestEncodeFileNameBase32 official vector)', () {
    const vectors = {
      '': '',
      '1': '64',
      '12': '64p0',
      '123': '64p36',
      '1234': '64p36d0',
      '12345': '64p36d1l',
      '123456': '64p36d1l6o',
      '1234567': '64p36d1l6org',
      '12345678': '64p36d1l6orjg',
    };

    test('Codec consistent', () {
      for (final e in vectors.entries) {
        final bytes = Uint8List.fromList(e.key.codeUnits);
        final encoded = encodeFilename(bytes, FilenameEncoding.base32);
        expect(encoded, equals(e.value), reason: 'encode("${e.key}")');
        // round trip
        final decoded = decodeFilename(encoded, FilenameEncoding.base32);
        expect(String.fromCharCodes(decoded), equals(e.key));
      }
    });
  });

  group('File size conversion (rclone TestEncryptedSize official vector)', () {
    test('EncryptedSize', () {
      expect(calculateEncryptedSize(0), equals(32));
      expect(calculateEncryptedSize(1), equals(32 + 16 + 1));
      expect(calculateEncryptedSize(65536), equals(32 + 16 + 65536));
      expect(calculateEncryptedSize(65537),
          equals(32 + 16 + 65536 + 16 + 1));
      expect(calculateEncryptedSize(1 << 20), equals(32 + 16 * (16 + 65536)));
    });

    test('DecryptedSize and EncryptedSize are mutually inverse', () {
      for (final size in [0, 1, 100, 65535, 65536, 65537, 1 << 20]) {
        expect(calculateDecryptedSize(calculateEncryptedSize(size)),
            equals(size),
            reason: 'size=$size');
      }
    });
  });

  group('File content streaming encryption and decryption', () {
    // rclone test: empty password → all zeros dataKey
    final dataKey = Uint8List(keyLengthData);

    test('Consistent round-trip across multiple dimensions (including block boundaries)', () {
      for (final size in [0, 1, 100, 65535, 65536, 65537, 200000]) {
        final plain = Uint8List.fromList(
            List.generate(size, (i) => (i * 31 + 7) & 0xFF));

        final enc = RcloneStreamEncrypter(
          dataKey: dataKey,
          header: RcloneFileHeader(nonce: Uint8List(fileHeaderNonceLength)),
        );
        final out = BytesBuilder();
        out.add(enc.process(plain));
        out.add(enc.finish());
        final cipher = out.toBytes() as Uint8List;

        // The file header must be RCLONE magic
        expect(String.fromCharCodes(cipher.sublist(0, fileMagicSize)),
            equals('RCLONE\x00\x00'));
        // The length follows the formula
        expect(cipher.length, equals(calculateEncryptedSize(size)));

        final dec = RcloneStreamDecrypter(dataKey: dataKey);
        final dOut = BytesBuilder();
        dOut.add(dec.process(cipher));
        dOut.add(dec.finish());
        expect(_eq(dOut.toBytes(), plain), isTrue, reason: 'size=$size');
      }
    });

    test('Random nonce (no header specified) round-trip consistency', () {
      // Regression case: the early implementation called `RcloneFileHeader.create()` twice in the initialization list,
      // The disk nonce and the encryption nonce are two random numbers, resulting in the file never being able to be decrypted.
      // Here it is forced to take the path of "not passing header".
      for (final size in [13, 70000, 200000]) {
        final plain = Uint8List.fromList(
            List.generate(size, (i) => (i * 13 + 5) & 0xFF));

        final enc = RcloneStreamEncrypter(dataKey: dataKey);
        final out = BytesBuilder();
        out.add(enc.process(plain));
        out.add(enc.finish());
        final cipher = out.toBytes() as Uint8List;

        final dec = RcloneStreamDecrypter(dataKey: dataKey);
        final dOut = BytesBuilder();
        dOut.add(dec.process(cipher));
        dOut.add(dec.finish());

        expect(dOut.toBytes().length, equals(size), reason: 'size=$size');
        expect(_eq(dOut.toBytes(), plain), isTrue, reason: 'size=$size');
      }
    });

    test('The results of chunked streaming data feeding are consistent', () {
      const total = 300000;
      final plain = Uint8List.fromList(
          List.generate(total, (i) => (i * 17 + 3) & 0xFF));

      final enc = RcloneStreamEncrypter(
        dataKey: dataKey,
        header: RcloneFileHeader(nonce: Uint8List(fileHeaderNonceLength)),
      );
      final out = BytesBuilder();
      var pos = 0;
      while (pos < total) {
        final n = (total - pos) < 8192 ? (total - pos) : 8192;
        out.add(enc.process(Uint8List.sublistView(plain, pos, pos + n)));
        pos += n;
      }
      out.add(enc.finish());
      final cipher = out.toBytes() as Uint8List;

      final dec = RcloneStreamDecrypter(dataKey: dataKey);
      final dOut = BytesBuilder();
      pos = 0;
      while (pos < cipher.length) {
        final n =
            (cipher.length - pos) < 7777 ? (cipher.length - pos) : 7777;
        dOut.add(dec.process(Uint8List.sublistView(cipher, pos, pos + n)));
        pos += n;
      }
      dOut.add(dec.finish());
      expect(_eq(dOut.toBytes(), plain), isTrue);
    });
  });
}

Uint8List _hex(String s) => Uint8List.fromList(
      List.generate(s.length ~/ 2,
          (i) => int.parse(s.substring(i * 2, i * 2 + 2), radix: 16)),
    );

String _toHex(List<int> b) =>
    b.map((e) => e.toRadixString(16).padLeft(2, '0')).join();

bool _eq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
