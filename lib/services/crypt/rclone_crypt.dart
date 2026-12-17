/// rclone crypt compatible encryption library - main entrance
///
/// Encryption formats fully aligned with the rclone crypt backend, supporting:
/// - Filename/directory name encryption (standard/obfuscate/off)
/// - File content streaming encryption/decryption (NACL SecretBox XSalsa20-Poly1305)
/// - Random access (seek) support
/// - 100% interoperable with encrypted folders created by rclone, OpenList
///
/// ## Usage example
///
/// ```dart
/// // Create encryptor
/// final crypt = RcloneCrypt(
///   config: RcloneCryptConfig(
///     password: 'mypassword',
///     salt: 'mysalt',
///     filenameEncryption: FilenameEncryption.standard,
///     filenameEncoding: FilenameEncoding.base32,
///     encryptedSuffix: '.bin',
///   ),
/// );
///
/// // Encrypted file name final encryptedName = crypt.encryptFileName('video.mp4'); // ->
/// '7p3qkx...base32.bin'
///
/// // Decrypted file name final decryptedName = crypt.decryptFileName(encryptedName); // ->
/// 'video.mp4'
///
/// // Encrypt file content (streaming) final encrypter = crypt.createEncrypter(); final header =
/// encrypter.header; final encryptedChunk1 = encrypter.process(chunk1); final encryptedChunk2 =
/// encrypter.process(chunk2); final encryptedFinal = encrypter.finish();
///
/// // Decrypt file content (streaming) final decrypter = crypt.createDecrypter(); final plainChunk1
/// = decrypter.process(encryptedChunk1); final plainChunk2 = decrypter.process(encryptedChunk2);
/// final plainFinal = decrypter.finish(); ```
library;

import 'dart:isolate';
import 'dart:typed_data';
import 'crypt_config.dart';
import 'scrypt.dart';
import 'filename_cipher.dart';
import 'stream_cipher.dart';

export 'crypt_config.dart';
export 'scrypt.dart'
    show
        RcloneDerivedKeys,
        deriveRcloneKeys,
        derivedKeyCacheKey,
        hasDerivedKeys,
        putDerivedKeysIntoCache,
        scrypt,
        Hkdf;
export 'filename_cipher.dart' show FilenameCipher, encodeFilename, decodeFilename;
export 'stream_cipher.dart' show
    RcloneFileHeader,
    RcloneStreamEncrypter,
    RcloneStreamDecrypter,
    SeekInfo,
    calculateSeekInfo,
    calculateEncryptedSize,
    calculateDecryptedSize,
    deriveBlockNonce;

/// rclone crypt compatible encryptor
class RcloneCrypt {
  final RcloneCryptConfig config;
  late final RcloneDerivedKeys _keys;
  late final FilenameCipher _filenameCipher;

  /// Create an encryptor
  ///
  /// Scrypt key derivation is automatically performed (may be slow, recommended in isolate)
  RcloneCrypt({required this.config}) {
    _keys = deriveRcloneKeys(
      config.password,
      salt: config.salt,
    );
    _filenameCipher = FilenameCipher(
      filenameKey: _keys.nameKey,
      nameTweak: _keys.nameTweak,
      encryption: config.filenameEncryption,
      encoding: config.filenameEncoding,
      suffix: config.encryptedSuffix,
    );
  }

  /// Create encryptors asynchronously: Scrypt key derivation is performed in isolate, without
  /// blocking the UI.
  ///
  /// The measured cold start of pure Dart's Scrypt(N=16384, r=8, p=1) takes **700~800 ms**, while
  /// hitting the cache only takes **16 µs** (see `scrypt.dart`'s `_keyCache`). The card when
  /// unlocking the safe mainly comes from here.
  static Future<RcloneCrypt> createAsync({
    required RcloneCryptConfig config,
  }) async {
    await prewarmAsync(config);
    return RcloneCrypt(config: config);
  }

  /// Warm up key derivation: run Scrypt in the isolate and backfill the main isolate's cache with
  /// the results.
  ///
  /// Backfilling is key - just returning the result to the caller is not enough: what actually
  /// constructs `RcloneCrypt` is the **synchronous** constructor of the main isolate, which will
  /// check `_keyCache`; not backfilling is equivalent to counting twice.
  ///
  /// If it has been cached, it will be returned directly (idempotent and can be called safely
  /// again).
  ///
  /// ⚠️ This **will not** make unlocking faster, it just replaces "UI freeze for 0.8 seconds" with
  /// "asynchronous wait for 0.8 seconds". To really speed things up, you need to replace the pure
  /// Dart Scrypt implementation.
  static Future<void> prewarmAsync(RcloneCryptConfig config) async {
    if (hasDerivedKeys(config.password, salt: config.salt)) return;
    // Capture only two strings: avoid sending the entire config object across the isolate boundary.
    final password = config.password;
    final salt = config.salt;
    final keys = await Isolate.run(
      () => deriveRcloneKeys(password, salt: salt),
    );
    putDerivedKeysIntoCache(password, salt: salt, keys: keys);
  }

  /// Get the derived key (advanced usage only, direct access generally not required)
  RcloneDerivedKeys get derivedKeys => _keys;

  /// ============================================================ File name encryption/decryption
  /// ============================================================

  /// Encrypted file name (encryption suffix will be added)
  String encryptFileName(String plainName) {
    return _filenameCipher.encrypt(plainName);
  }

  /// Decrypt file name (encryption suffix will be automatically removed)
  String decryptFileName(String encryptedName) {
    return _filenameCipher.decrypt(encryptedName);
  }

  /// Encrypted directory name (without adding suffix)
  String encryptDirName(String plainName) {
    if (!config.directoryNameEncryption) {
      return plainName;
    }
    return _filenameCipher.encryptDirName(plainName);
  }

  /// Decrypt directory name
  String decryptDirName(String encryptedName) {
    if (!config.directoryNameEncryption) {
      return encryptedName;
    }
    return _filenameCipher.decryptDirName(encryptedName);
  }

  /// ============================================================ Path encryption/decryption
  /// ============================================================

  /// Encrypt the full path (each path segment is encrypted separately)
  String encryptPath(String plainPath) {
    if (plainPath.isEmpty || plainPath == '/') return plainPath;

    final segments = plainPath.split('/');
    final encryptedSegments = <String>[];

    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      if (segment.isEmpty) {
        encryptedSegments.add(segment);
        continue;
      }

      // Determine whether it is the last paragraph (maybe a file)
      final isLast = i == segments.length - 1;
      if (isLast && _looksLikeFileName(segment)) {
        // File name: add suffix
        encryptedSegments.add(encryptFileName(segment));
      } else {
        // Directory name: no suffix added
        encryptedSegments.add(encryptDirName(segment));
      }
    }

    return encryptedSegments.join('/');
  }

  /// Decrypt full path
  String decryptPath(String encryptedPath) {
    if (encryptedPath.isEmpty || encryptedPath == '/') return encryptedPath;

    final segments = encryptedPath.split('/');
    final decryptedSegments = <String>[];

    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      if (segment.isEmpty) {
        decryptedSegments.add(segment);
        continue;
      }

      try {
        // Attempt to decrypt as filename (suffix will be removed automatically)
        decryptedSegments.add(decryptFileName(segment));
      } catch (_) {
        try {
          // Attempt to decrypt as directory name
          decryptedSegments.add(decryptDirName(segment));
        } catch (_) {
          // Decryption failed, original text retained
          decryptedSegments.add(segment);
        }
      }
    }

    return decryptedSegments.join('/');
  }

  /// Determine whether it looks like a file name (including extension)
  bool _looksLikeFileName(String name) {
    final dotIndex = name.lastIndexOf('.');
    return dotIndex > 0 && dotIndex < name.length - 1;
  }

  /// ============================================================== File content
  /// encryption/decryption (streaming) ============================================================

  /// Create a streaming cipher
  ///
  /// [header] Optional, specify the file header (including salt), if not specified, it will be
  /// randomly generated.
  RcloneStreamEncrypter createEncrypter({RcloneFileHeader? header}) {
    return RcloneStreamEncrypter(
      dataKey: _keys.dataKey,
      header: header,
    );
  }

  /// Create a streaming decryptor
  RcloneStreamDecrypter createDecrypter() {
    return RcloneStreamDecrypter(dataKey: _keys.dataKey);
  }

  /// ============================================================== File size conversion
  /// ==============================================================

  /// Calculate the encrypted file size
  int encryptedSize(int plainSize) => calculateEncryptedSize(plainSize);

  /// Calculate decrypted file size
  int decryptedSize(int encryptedSize) => calculateDecryptedSize(encryptedSize);

  /// ============================================================ Random access (seek)
  /// ============================================================

  /// Calculate seek information based on plaintext offset
  SeekInfo seekInfo(int plainOffset, int totalEncryptedSize) =>
      calculateSeekInfo(plainOffset, totalEncryptedSize);

  /// Decrypt a single block (for random access)
  ///
  /// [encryptedBlock] Complete cipher block (16 bytes nonce + ciphertext + 16 bytes tag)
  /// [blockIndex] Block index
  Uint8List decryptBlock(Uint8List encryptedBlock, int blockIndex) {
    // Use the internal logic in stream_cipher directly
    // Here we decrypt by creating a temporary decrypter
    // A more efficient way is to call the bottom layer directly, but for the sake of encapsulation, temporary objects are used here.
    final decrypter = RcloneStreamDecrypter(dataKey: _keys.dataKey);
    // Feed the file header first (initialization)
    decrypter.process(RcloneFileHeader.create().toBytes());
    // Then feed the encrypted block
    return Uint8List.fromList(decrypter.process(encryptedBlock));
  }
}
