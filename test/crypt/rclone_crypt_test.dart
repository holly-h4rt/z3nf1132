/// rclone crypt compatible encryption library - unit test
///
/// Test coverage:
/// 1. Scrypt key derivation
/// 2. File name encryption/decryption (standard/obfuscate/off)
/// 3. File header parsing/generation
/// 4. Streaming encryption/decryption
/// 5. File size conversion
/// 6. End-to-end testing
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/crypt/crypt.dart';

void main() {
  group('Scrypt key derivation', () {
    test('Derive a 64-byte key', () {
      final keys = deriveRcloneKeys('password', salt: 'salt');
      expect(keys.filenameKey.length, 32);
      expect(keys.dataKey.length, 32);
    });

    test('Same password and salt derive the same key', () {
      final keys1 = deriveRcloneKeys('testpassword', salt: 'testsalt');
      final keys2 = deriveRcloneKeys('testpassword', salt: 'testsalt');
      expect(keys1.filenameKey, equals(keys2.filenameKey));
      expect(keys1.dataKey, equals(keys2.dataKey));
    });

    test('Different passwords derive different keys', () {
      final keys1 = deriveRcloneKeys('password1', salt: 'salt');
      final keys2 = deriveRcloneKeys('password2', salt: 'salt');
      expect(keys1.filenameKey, isNot(equals(keys2.filenameKey)));
    });

    test('Different salt values derive different keys', () {
      final keys1 = deriveRcloneKeys('password', salt: 'salt1');
      final keys2 = deriveRcloneKeys('password', salt: 'salt2');
      expect(keys1.filenameKey, isNot(equals(keys2.filenameKey)));
    });

    test('Empty salt values can also derive keys', () {
      final keys = deriveRcloneKeys('password');
      expect(keys.filenameKey.length, 32);
      expect(keys.dataKey.length, 32);
    });
  });

  group('File name encryption/decryption', () {
    final config = RcloneCryptConfig(
      password: 'testpassword',
      salt: 'testsalt',
      filenameEncryption: FilenameEncryption.standard,
      filenameEncoding: FilenameEncoding.base32,
      encryptedSuffix: '.bin',
    );
    final crypt = RcloneCrypt(config: config);

    test('standard mode: file names are different after encryption', () {
      const plain = 'video.mp4';
      final encrypted = crypt.encryptFileName(plain);
      expect(encrypted, isNot(equals(plain)));
      expect(encrypted.endsWith('.bin'), isTrue);
    });

    test('Standard mode: decrypt and restore after encryption', () {
      const plain = 'video.mp4';
      final encrypted = crypt.encryptFileName(plain);
      final decrypted = crypt.decryptFileName(encrypted);
      expect(decrypted, equals(plain));
    });

    test('standard mode: Chinese file name', () {
      const plain = 'video file.mp4';
      final encrypted = crypt.encryptFileName(plain);
      final decrypted = crypt.decryptFileName(encrypted);
      expect(decrypted, equals(plain));
    });

    test('standard mode: long file names', () {
      final plain = 'a' * 100 + '.txt';
      final encrypted = crypt.encryptFileName(plain);
      final decrypted = crypt.decryptFileName(encrypted);
      expect(decrypted, equals(plain));
    });

    test('Standard mode: The same file name has the same encryption result (deterministic encryption)', () {
      const plain = 'test.txt';
      final enc1 = crypt.encryptFileName(plain);
      final enc2 = crypt.encryptFileName(plain);
      expect(enc1, equals(enc2));
    });

    test('off mode: no encryption', () {
      final offConfig = config.copyWith(filenameEncryption: FilenameEncryption.off);
      final offCrypt = RcloneCrypt(config: offConfig);
      const plain = 'video.mp4';
      final encrypted = offCrypt.encryptFileName(plain);
      expect(encrypted, equals(plain));
      final decrypted = offCrypt.decryptFileName(encrypted);
      expect(decrypted, equals(plain));
    });

    test('obfuscate mode: decrypt and restore after encryption', () {
      final obfConfig = config.copyWith(filenameEncryption: FilenameEncryption.obfuscate);
      final obfCrypt = RcloneCrypt(config: obfConfig);
      const plain = 'video.mp4';
      final encrypted = obfCrypt.encryptFileName(plain);
      expect(encrypted, isNot(equals(plain)));
      final decrypted = obfCrypt.decryptFileName(encrypted);
      expect(decrypted, equals(plain));
    });

    test('base64 encoding', () {
      final b64Config = config.copyWith(filenameEncoding: FilenameEncoding.base64);
      final b64Crypt = RcloneCrypt(config: b64Config);
      const plain = 'test.txt';
      final encrypted = b64Crypt.encryptFileName(plain);
      final decrypted = b64Crypt.decryptFileName(encrypted);
      expect(decrypted, equals(plain));
    });

    test('Directory name encryption', () {
      const plain = 'MyDocuments';
      final encrypted = crypt.encryptDirName(plain);
      expect(encrypted, isNot(equals(plain)));
      final decrypted = crypt.decryptDirName(encrypted);
      expect(decrypted, equals(plain));
    });

    test('Directory name encryption is turned off', () {
      final noDirConfig = config.copyWith(directoryNameEncryption: false);
      final noDirCrypt = RcloneCrypt(config: noDirConfig);
      const plain = 'MyDocuments';
      final encrypted = noDirCrypt.encryptDirName(plain);
      expect(encrypted, equals(plain));
    });
  });

  group('File header', () {
    test('Generate and parse file headers', () {
      final header = RcloneFileHeader.create();
      // rclone file header = magic(8) + nonce(24), no version / salt
      expect(header.nonce.length, equals(fileHeaderNonceLength));

      final bytes = header.toBytes();
      expect(bytes.length, equals(fileHeaderSize));

      // magic must be uppercase "RCLONE\x00\x00" (lowercase will be incompatible with rclone)
      expect(
        String.fromCharCodes(bytes.sublist(0, fileMagicSize)),
        equals('RCLONE\x00\x00'),
      );

      final parsed = RcloneFileHeader.parse(bytes);
      expect(parsed.nonce, equals(header.nonce));
    });

    test('File header magic verification', () {
      final bytes = Uint8List(32);
      // Wrong magic written
      bytes.setRange(0, 8, 'wrongmag'.codeUnits);
      expect(
        () => RcloneFileHeader.parse(bytes),
        throwsA(isA<FormatException>()),
      );
    });

    test('Insufficient file header data', () {
      final bytes = Uint8List(16);
      expect(
        () => RcloneFileHeader.parse(bytes),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('Streaming encryption/decryption', () {
    final config = RcloneCryptConfig(
      password: 'testpassword',
      salt: 'testsalt',
      filenameEncryption: FilenameEncryption.standard,
      filenameEncoding: FilenameEncoding.base32,
      encryptedSuffix: '.bin',
    );
    final crypt = RcloneCrypt(config: config);

    test('Small file encryption and decryption', () {
      final plainData = Uint8List.fromList('Hello, World!'.codeUnits);

      final encrypter = crypt.createEncrypter();
      final encrypted = <int>[
        ...encrypter.process(plainData),
        ...encrypter.finish(),
      ];

      expect(encrypted.length, greaterThan(plainData.length));

      final decrypter = crypt.createDecrypter();
      final decrypted = <int>[
        ...decrypter.process(encrypted),
        ...decrypter.finish(),
      ];

      expect(decrypted, equals(plainData));
    });

    test('Large file (multi-block) encryption and decryption', () {
      // Generates 200KB of data (over 64KB block size, ~4 blocks)
      final plainData = Uint8List(200 * 1024);
      for (var i = 0; i < plainData.length; i++) {
        plainData[i] = i % 256;
      }

      final encrypter = crypt.createEncrypter();
      final encrypted = <int>[
        ...encrypter.process(plainData.sublist(0, 50 * 1024)),
        ...encrypter.process(plainData.sublist(50 * 1024, 100 * 1024)),
        ...encrypter.process(plainData.sublist(100 * 1024, 150 * 1024)),
        ...encrypter.process(plainData.sublist(150 * 1024)),
        ...encrypter.finish(),
      ];

      final decrypter = crypt.createDecrypter();
      final decrypted = <int>[
        ...decrypter.process(encrypted),
        ...decrypter.finish(),
      ];

      expect(decrypted.length, equals(plainData.length));
      expect(decrypted, equals(plainData));
    });

    test('Empty file encryption and decryption', () {
      final encrypter = crypt.createEncrypter();
      final encrypted = <int>[...encrypter.finish()];

      // Empty files only have headers
      expect(encrypted.length, equals(32));

      final decrypter = crypt.createDecrypter();
      final decrypted = <int>[
        ...decrypter.process(encrypted),
        ...decrypter.finish(),
      ];

      expect(decrypted.length, equals(0));
    });

    test('Single block size file (64KB)', () {
      final plainData = Uint8List(cryptBlockSize);
      for (var i = 0; i < plainData.length; i++) {
        plainData[i] = (i * 7) % 256;
      }

      final encrypter = crypt.createEncrypter();
      final encrypted = <int>[
        ...encrypter.process(plainData),
        ...encrypter.finish(),
      ];

      final decrypter = crypt.createDecrypter();
      final decrypted = <int>[
        ...decrypter.process(encrypted),
        ...decrypter.finish(),
      ];

      expect(decrypted, equals(plainData));
    });
  });

  group('File size conversion', () {
    test('Empty file encryption size', () {
      expect(calculateEncryptedSize(0), equals(32));
    });

    test('Small block file encryption size', () {
      // rclone: The block overhead is only Poly1305 tag(16), and the nonce is not placed on the disk.
      // 100 bytes plaintext: 32 headers + 100 ciphertext + 16 tags = 148
      expect(calculateEncryptedSize(100), equals(32 + 100 + blockOverhead));
    });

    test('Single block file encryption size', () {
      // 64KB plain text: 32 headers + (64KB + 16)
      expect(
          calculateEncryptedSize(cryptBlockSize),
          equals(32 + cryptBlockSize + blockOverhead));
    });

    test('Multi-block file encryption size', () {
      // 100KB plaintext: 1 complete block (64KB+16) + 1 block (36KB+16) + 32 headers
      final plainSize = 100 * 1024;
      final expected = 32 +
          (cryptBlockSize + blockOverhead) +
          ((plainSize - cryptBlockSize) + blockOverhead);
      expect(calculateEncryptedSize(plainSize), equals(expected));
    });

    test('Encryption size reverse calculation', () {
      const plainSize = 12345;
      final encryptedSize = calculateEncryptedSize(plainSize);
      final decryptedSize = calculateDecryptedSize(encryptedSize);
      expect(decryptedSize, equals(plainSize));
    });

    test('Empty file decryption size', () {
      expect(calculateDecryptedSize(32), equals(0));
    });
  });

  group('End-to-end testing', () {
    test('Complete process: Create encryptor -> Encrypt file name and content -> Decrypt and restore', () {
      final config = RcloneCryptConfig(
        password: 'mypassword123',
        salt: 'mysalt456',
        filenameEncryption: FilenameEncryption.standard,
        directoryNameEncryption: true,
        filenameEncoding: FilenameEncoding.base32,
        encryptedSuffix: '.bin',
      );
      final crypt = RcloneCrypt(config: config);

      // Encrypted file name
      const fileName = 'my video.mp4';
      final encryptedName = crypt.encryptFileName(fileName);
      expect(encryptedName.endsWith('.bin'), isTrue);
      expect(encryptedName, isNot(contains(fileName)));

      // Decrypted file name
      final decryptedName = crypt.decryptFileName(encryptedName);
      expect(decryptedName, equals(fileName));

      // Encrypted directory name
      const dirName = 'my folder';
      final encryptedDir = crypt.encryptDirName(dirName);
      final decryptedDir = crypt.decryptDirName(encryptedDir);
      expect(decryptedDir, equals(dirName));

      // Encrypt file contents
      final plainContent = Uint8List(50 * 1024);
      for (var i = 0; i < plainContent.length; i++) {
        plainContent[i] = (i * 13 + 7) % 256;
      }

      final encrypter = crypt.createEncrypter();
      final encryptedContent = <int>[
        ...encrypter.process(plainContent),
        ...encrypter.finish(),
      ];

      // Verify that encrypted content is not equal to plain text
      var isDifferent = false;
      for (var i = 0; i < plainContent.length && i < encryptedContent.length; i++) {
        if (encryptedContent[i + 32] != plainContent[i]) {
          isDifferent = true;
          break;
        }
      }
      expect(isDifferent, isTrue);

      // Decrypt file contents
      final decrypter = crypt.createDecrypter();
      final decryptedContent = <int>[
        ...decrypter.process(encryptedContent),
        ...decrypter.finish(),
      ];

      expect(decryptedContent, equals(plainContent));
    });

    test('Different passwords cannot be decrypted', () {
      final config1 = RcloneCryptConfig(
        password: 'password1',
        filenameEncryption: FilenameEncryption.standard,
        filenameEncoding: FilenameEncoding.base32,
        encryptedSuffix: '.bin',
      );
      final crypt1 = RcloneCrypt(config: config1);

      final config2 = RcloneCryptConfig(
        password: 'password2',
        filenameEncryption: FilenameEncryption.standard,
        filenameEncoding: FilenameEncoding.base32,
        encryptedSuffix: '.bin',
      );
      final crypt2 = RcloneCrypt(config: config2);

      // Encrypted with crypt1 (with data larger than 64KB, ensure process() will handle full blocks)
      final plainData = Uint8List(100 * 1024);
      for (var i = 0; i < plainData.length; i++) {
        plainData[i] = i % 256;
      }
      final encrypter = crypt1.createEncrypter();
      final encrypted = <int>[
        ...encrypter.process(plainData),
        ...encrypter.finish(),
      ];

      // Decryption with crypt2 should fail (Poly1305 tag verification fails)
      final decrypter = crypt2.createDecrypter();
      expect(
        () => decrypter.process(encrypted),
        throwsA(anything),
      );
    });
  });
}
