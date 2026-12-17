/// File name/directory name encryption and decryption + encoding implementation
///
/// Strictly aligned filename encryption for rclone crypt:
/// - standard: PKCS7 padding + EME(AES-256) wide block encryption + base32/base64/base32768 encoding
/// - obfuscate: simple obfuscation
/// - off: no encryption
library;

import 'dart:convert';
import 'dart:typed_data';
import 'crypt_config.dart';
import 'eme.dart';

/// ============================================================== Filename Encoder
/// ==============================================================

/// base32 encoder (rclone's caseInsensitiveBase32Encoding)
///
/// rclone uses **`base32.HexEncoding`** (the base32hex extended alphabet of RFC4648) instead of
/// standard base32! The alphabet is `0123456789abcdefghijklmnopqrstuv`. Then remove the `=` padding
/// and convert it to lowercase.
///
/// Official vector: encode("1") == "64" (standard base32 will get "ge", the two are incompatible).
class _Base32Codec {
  /// base32hex alphabet (lowercase form of RFC4648 "Extended Hex" alphabet)
  static const String _alphabet = '0123456789abcdefghijklmnopqrstuv';

  static String encode(Uint8List data) {
    if (data.isEmpty) return '';

    final result = StringBuffer();
    var bits = 0;
    var value = 0;

    for (final byte in data) {
      value = (value << 8) | byte;
      bits += 8;
      while (bits >= 5) {
        bits -= 5;
        result.write(_alphabet[(value >> bits) & 0x1f]);
      }
    }

    if (bits > 0) {
      result.write(_alphabet[(value << (5 - bits)) & 0x1f]);
    }

    return result.toString();
  }

  static Uint8List decode(String encoded) {
    if (encoded.isEmpty) return Uint8List(0);

    // rclone requires that the ciphertext does not have padding and is not case-sensitive (convert to lowercase first)
    final lower = encoded.toLowerCase();

    final result = BytesBuilder();
    var bits = 0;
    var value = 0;

    for (final char in lower.codeUnits) {
      final int index;
      if (char >= 0x30 && char <= 0x39) {
        index = char - 0x30; // '0'..'9' → 0..9
      } else if (char >= 0x61 && char <= 0x76) {
        index = char - 0x61 + 10; // 'a'..'v' → 10..31
      } else {
        throw FormatException('Invalid base32hex character: $char');
      }
      value = (value << 5) | index;
      bits += 5;
      if (bits >= 8) {
        bits -= 8;
        result.addByte((value >> bits) & 0xff);
      }
    }

    return result.toBytes();
  }
}

/// base64 URL safe encoder (rclone uses base64 URL safe without padding)
class _Base64UrlCodec {
  static String encode(Uint8List data) {
    return base64Url.encode(data).replaceAll('=', '');
  }

  static Uint8List decode(String encoded) {
    // Complete padding
    var padded = encoded;
    while (padded.length % 4 != 0) {
      padded += '=';
    }
    return base64Url.decode(padded);
  }
}

/// base32768 encoder (supported by rclone, uses UTF-16 character range)
///
/// base32768 uses 2^15 = 32768 characters, each representing 15 bits. The character range used by
/// rclone is U+4E00 to U+4E00 + 32767 (CJK unified ideograms).
class _Base32768Codec {
  static const int _base = 32768;
  static const int _startChar = 0x4E00; // CJK Uniform ideogram start

  static String encode(Uint8List data) {
    if (data.isEmpty) return '';

    final result = StringBuffer();
    var bits = 0;
    var value = 0;

    for (final byte in data) {
      value = (value << 8) | byte;
      bits += 8;
      while (bits >= 15) {
        bits -= 15;
        final code = _startChar + ((value >> bits) & (_base - 1));
        result.writeCharCode(code);
      }
    }

    if (bits > 0) {
      final code = _startChar + ((value << (15 - bits)) & (_base - 1));
      result.writeCharCode(code);
    }

    return result.toString();
  }

  static Uint8List decode(String encoded) {
    if (encoded.isEmpty) return Uint8List(0);

    final result = BytesBuilder();
    var bits = 0;
    var value = 0;

    for (final code in encoded.codeUnits) {
      final index = code - _startChar;
      if (index < 0 || index >= _base) {
        throw FormatException('Invalid base32768 character: U+${code.toRadixString(16)}');
      }
      value = (value << 15) | index;
      bits += 15;
      while (bits >= 8) {
        bits -= 8;
        result.addByte((value >> bits) & 0xff);
      }
    }

    return result.toBytes();
  }
}

/// encoded file name
String encodeFilename(Uint8List data, FilenameEncoding encoding) {
  switch (encoding) {
    case FilenameEncoding.base32:
      return _Base32Codec.encode(data);
    case FilenameEncoding.base64:
      return _Base64UrlCodec.encode(data);
    case FilenameEncoding.base32768:
      return _Base32768Codec.encode(data);
  }
}

/// Decode file name
Uint8List decodeFilename(String encoded, FilenameEncoding encoding) {
  switch (encoding) {
    case FilenameEncoding.base32:
      return _Base32Codec.decode(encoded);
    case FilenameEncoding.base64:
      return _Base64UrlCodec.decode(encoded);
    case FilenameEncoding.base32768:
      return _Base32768Codec.decode(encoded);
  }
}

/// ============================================================== Filename Encryptor
/// ==============================================================

/// rclone crypt filename encryptor
class FilenameCipher {
  final Uint8List _filenameKey;
  final FilenameEncryption _encryption;
  final FilenameEncoding _encoding;
  final String _suffix;

  late final Aes256? _aes;
  Uint8List? _nameTweak;

  FilenameCipher({
    required Uint8List filenameKey,
    required FilenameEncryption encryption,
    required FilenameEncoding encoding,
    required String suffix,
    Uint8List? nameTweak,
  })  : _filenameKey = filenameKey,
        _encryption = encryption,
        _encoding = encoding,
        _suffix = suffix {
    if (_encryption == FilenameEncryption.standard) {
      // rclone: `c.block, err = aes.NewCipher(c.nameKey[:])` → AES-256
      _aes = Aes256(filenameKey);
      _nameTweak = nameTweak;
    } else {
      _aes = null;
    }
  }

  /// Encrypted file name
  String encrypt(String plainName) {
    if (plainName.isEmpty) {
      throw ArgumentError('Filename cannot be empty');
    }

    switch (_encryption) {
      case FilenameEncryption.off:
        return plainName;

      case FilenameEncryption.standard:
        return '${_encryptStandard(plainName)}$_suffix';

      case FilenameEncryption.obfuscate:
        return '${_encryptObfuscate(plainName)}$_suffix';
    }
  }

  /// Decrypted file name
  String decrypt(String encryptedName) {
    // Remove encryption suffix
    var name = encryptedName;
    if (_suffix.isNotEmpty && name.endsWith(_suffix)) {
      name = name.substring(0, name.length - _suffix.length);
    }

    if (name.isEmpty) {
      throw ArgumentError('Encrypted filename cannot be empty');
    }

    switch (_encryption) {
      case FilenameEncryption.off:
        return name;

      case FilenameEncryption.standard:
        return _decryptStandard(name);

      case FilenameEncryption.obfuscate:
        return _decryptObfuscate(name);
    }
  }

  /// Encrypt directory name (same as file name encryption, but directory name without suffix)
  String encryptDirName(String plainName) {
    if (plainName.isEmpty || plainName == '.') return plainName;

    switch (_encryption) {
      case FilenameEncryption.off:
        return plainName;
      case FilenameEncryption.standard:
        return _encryptStandard(plainName);
      case FilenameEncryption.obfuscate:
        return _encryptObfuscate(plainName);
    }
  }

  /// Decrypt directory name
  String decryptDirName(String encryptedName) {
    if (encryptedName.isEmpty || encryptedName == '.') return encryptedName;

    switch (_encryption) {
      case FilenameEncryption.off:
        return encryptedName;
      case FilenameEncryption.standard:
        return _decryptStandard(encryptedName);
      case FilenameEncryption.obfuscate:
        return _decryptObfuscate(encryptedName);
    }
  }

  /// ============================================================== standard mode: PKCS7 +
  /// EME(AES-256) + encoding ================================================================
  ///
  /// Strictly align rclone `encryptSegment` / `decryptSegment`: ```go padded:= pkcs7.Pad(16,
  /// []byte(plaintext)) ct:= eme.Transform(c.block, c.nameTweak[:], padded, DirectionEncrypt)
  /// return c.fileNameEnc.EncodeToString(ct) ``` EME is **deterministic** encryption: the same file
  /// name + the same tweak must get the same ciphertext. This is the prerequisite for rclone to be
  /// able to find files by name.

  String _encryptStandard(String plainName) {
    if (plainName.isEmpty) return '';

    final aes = _aes;
    final tweak = _nameTweak;
    if (aes == null || tweak == null) {
      throw StateError('standard filename encryption requires nameKey and nameTweak');
    }

    final padded = pkcs7Pad(nameCipherBlockSize, utf8.encode(plainName));
    final ciphertext = emeTransform(aes, tweak, padded, true);
    return encodeFilename(ciphertext, _encoding);
  }

  String _decryptStandard(String encodedName) {
    if (encodedName.isEmpty) return '';

    final aes = _aes;
    final tweak = _nameTweak;
    if (aes == null || tweak == null) {
      throw StateError('standard filename decryption requires nameKey and nameTweak');
    }

    final raw = decodeFilename(encodedName, _encoding);
    if (raw.length % nameCipherBlockSize != 0) {
      throw FormatException('Encrypted filename length is not a multiple of 16: ${raw.length}');
    }
    if (raw.isEmpty) {
      throw FormatException('Encrypted filename is empty');
    }
    if (raw.length > 2048) {
      throw FormatException('Encrypted filename is too long: ${raw.length}');
    }

    final padded = emeTransform(aes, tweak, raw, false);
    final plain = pkcs7Unpad(nameCipherBlockSize, padded);
    return utf8.decode(plain);
  }

  /// ============================================================== obfuscate mode: simple XOR +
  /// displacement obfuscation ============================================================
  ///
  /// rclone's obfuscate algorithm:
  /// 1. Derive a 256-byte permutation table from the filename key
  /// 2. Replace each byte
  /// 3. This is not true encryption, just obfuscation to prevent the file name from being directly recognized

  late final List<int> _obfuscateTable = _buildObfuscateTable();

  List<int> _buildObfuscateTable() {
    // Derive a 256-byte pseudo-random sequence from the filename key
    final table = List<int>.generate(256, (i) => i);
    var keyIndex = 0;
    var j = 0;

    // Fisher-Yates shuffle, using filename key as seed
    for (var i = 255; i > 0; i--) {
      j = (j + table[i] + _filenameKey[keyIndex % _filenameKey.length]) % 256;
      final temp = table[i];
      table[i] = table[j];
      table[j] = temp;
      keyIndex++;
    }

    return table;
  }

  String _encryptObfuscate(String plainName) {
    final plainBytes = utf8.encode(plainName);
    final result = BytesBuilder();

    for (var i = 0; i < plainBytes.length; i++) {
      var b = plainBytes[i];
      // Displacement: each byte plus its position index (mod 256)
      b = (b + i) % 256;
      // replacement
      b = _obfuscateTable[b];
      result.addByte(b);
    }

    final encoded = encodeFilename(result.toBytes(), _encoding);
    return encoded;
  }

  String _decryptObfuscate(String encodedName) {
    final decoded = decodeFilename(encodedName, _encoding);
    // Construct inverse permutation table
    final inverseTable = List<int>.filled(256, 0);
    for (var i = 0; i < 256; i++) {
      inverseTable[_obfuscateTable[i]] = i;
    }

    final result = BytesBuilder();
    for (var i = 0; i < decoded.length; i++) {
      var b = decoded[i];
      // inverse permutation
      b = inverseTable[b];
      // inverse displacement
      b = (b - i) % 256;
      if (b < 0) b += 256;
      result.addByte(b);
    }

    return utf8.decode(result.toBytes());
  }
}
