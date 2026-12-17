/// Scrypt key derivation + HKDF implementation
///
/// Strictly aligned key derivation for rclone crypt (backend/crypt/cipher.go of Cipher.Key):
/// - Scrypt(N=16384, r=8, p=1, keyLen=**80**)
/// - 80 byte segmentation: dataKey(32) + nameKey(32) + nameTweak(16)
library;

import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart' as crypto;
import 'package:pinenacl/src/key_derivation/pbkdf2.dart';
import 'crypt_config.dart';

/// ============================================================ Salsa20/8 Core functions (BlockMix
/// for Scrypt) ============================================================
///
/// Strict alignment RFC 7914 Section 3 `salsa20_word_specification` (exactly consistent with golang
/// x/crypto/scrypt, libsodium, rclone/OpenList). Note: scrypt treats the entire 64-byte block
/// directly as state and does not inject sigma constants.

/// Salsa20/8 Core transformation: 8-round (= 4 double-round) transformations on 16 uint32
///
/// RFC 7914 Verbatim column transformation + row transformation of section 3, loop 4 times
/// (Salsa20/8). Input/output are both 64 bytes (16 uint32, little endian). The writing method of
/// offset `block.length - 64` has been checked line by line RFC 7914 and the golang source code.
Uint8List _salsa20Core8(Uint8List input) {
  assert(input.length == 64);

  // Parses to 16 uint32s (little endian)
  final x = List<int>.filled(16, 0);
  for (var i = 0; i < 16; i++) {
    x[i] = (input[i * 4]) |
        (input[i * 4 + 1] << 8) |
        (input[i * 4 + 2] << 16) |
        (input[i * 4 + 3] << 24);
  }

  // save original value
  final z = List<int>.from(x);

  // Salsa20/8 = 4 double-rounds (each round = one column transformation + one row transformation).
  for (var i = 0; i < 4; i++) {
    // ---- Column rounds ----
    x[4] ^= _rotl((x[0] + x[12]) & 0xffffffff, 7);
    x[8] ^= _rotl((x[4] + x[0]) & 0xffffffff, 9);
    x[12] ^= _rotl((x[8] + x[4]) & 0xffffffff, 13);
    x[0] ^= _rotl((x[12] + x[8]) & 0xffffffff, 18);
    x[9] ^= _rotl((x[5] + x[1]) & 0xffffffff, 7);
    x[13] ^= _rotl((x[9] + x[5]) & 0xffffffff, 9);
    x[1] ^= _rotl((x[13] + x[9]) & 0xffffffff, 13);
    x[5] ^= _rotl((x[1] + x[13]) & 0xffffffff, 18);
    x[14] ^= _rotl((x[10] + x[6]) & 0xffffffff, 7);
    x[2] ^= _rotl((x[14] + x[10]) & 0xffffffff, 9);
    x[6] ^= _rotl((x[2] + x[14]) & 0xffffffff, 13);
    x[10] ^= _rotl((x[6] + x[2]) & 0xffffffff, 18);
    x[3] ^= _rotl((x[15] + x[11]) & 0xffffffff, 7);
    x[7] ^= _rotl((x[3] + x[15]) & 0xffffffff, 9);
    x[11] ^= _rotl((x[7] + x[3]) & 0xffffffff, 13);
    x[15] ^= _rotl((x[11] + x[7]) & 0xffffffff, 18);
    // ---- Row rounds ----
    x[1] ^= _rotl((x[0] + x[3]) & 0xffffffff, 7);
    x[2] ^= _rotl((x[1] + x[0]) & 0xffffffff, 9);
    x[3] ^= _rotl((x[2] + x[1]) & 0xffffffff, 13);
    x[0] ^= _rotl((x[3] + x[2]) & 0xffffffff, 18);
    x[6] ^= _rotl((x[5] + x[4]) & 0xffffffff, 7);
    x[7] ^= _rotl((x[6] + x[5]) & 0xffffffff, 9);
    x[4] ^= _rotl((x[7] + x[6]) & 0xffffffff, 13);
    x[5] ^= _rotl((x[4] + x[7]) & 0xffffffff, 18);
    x[11] ^= _rotl((x[10] + x[9]) & 0xffffffff, 7);
    x[8] ^= _rotl((x[11] + x[10]) & 0xffffffff, 9);
    x[9] ^= _rotl((x[8] + x[11]) & 0xffffffff, 13);
    x[10] ^= _rotl((x[9] + x[8]) & 0xffffffff, 18);
    x[12] ^= _rotl((x[15] + x[14]) & 0xffffffff, 7);
    x[13] ^= _rotl((x[12] + x[15]) & 0xffffffff, 9);
    x[14] ^= _rotl((x[13] + x[12]) & 0xffffffff, 13);
    x[15] ^= _rotl((x[14] + x[13]) & 0xffffffff, 18);
  }

  // Output = original value + transformed value
  final output = Uint8List(64);
  for (var i = 0; i < 16; i++) {
    final v = (x[i] + z[i]) & 0xffffffff;
    output[i * 4] = v & 0xff;
    output[i * 4 + 1] = (v >> 8) & 0xff;
    output[i * 4 + 2] = (v >> 16) & 0xff;
    output[i * 4 + 3] = (v >> 24) & 0xff;
  }

  return output;
}

/// 32-bit integer circular left shift
int _rotl(int v, int n) {
  v &= 0xffffffff;
  return ((v << n) | (v >> (32 - n))) & 0xffffffff;
}

/// ============================================================== Scrypt core algorithm
/// ==============================================================

/// Scrypt key derivation function
///
/// parameter:
/// - [password]: Password
/// - [salt]: salt value
/// - [N]: CPU/memory overhead parameter (must be a power of 2, rclone uses 16384)
/// - [r]: block size parameter (rclone uses 8)
/// - [p]: parallelization parameters (rclone uses 1)
/// - [keyLength]: Output key length (rclone uses 64)
Uint8List scrypt(
  List<int> password,
  List<int> salt, {
  int N = 16384,
  int r = 8,
  int p = 1,
  int keyLength = 64,
}) {
  // 1. PBKDF2 Initial derivation: 128 * r * p bytes
  final initialLen = 128 * r * p;
  final initial = PBKDF2.hmac_sha256(
    Uint8List.fromList(password),
    Uint8List.fromList(salt),
    1,
    initialLen,
  );

  // 2. Execute ROMix for each p block
  final blockSize = 128 * r;
  for (var i = 0; i < p; i++) {
    final block = initial.sublist(i * blockSize, (i + 1) * blockSize);
    final mixed = _romix(block, N, r);
    initial.setRange(i * blockSize, (i + 1) * blockSize, mixed);
  }

  // 3. PBKDF2 again to derive the final key
  return PBKDF2.hmac_sha256(
    Uint8List.fromList(password),
    initial,
    1,
    keyLength,
  );
}

/// ROMix functions: Scrypt's memory-hard core
Uint8List _romix(Uint8List block, int N, int r) {
  final blockSize = 128 * r;
  assert(block.length == blockSize);

  // Allocate V array: N blocks, each blockSize bytes
  // For memory efficiency, use List<Uint8List>
  final v = List<Uint8List>.filled(N, Uint8List(0), growable: false);

  var x = Uint8List.fromList(block);

  // First loop: x = BlockMix(x), stored in V
  for (var i = 0; i < N; i++) {
    v[i] = Uint8List.fromList(x);
    x = _blockMix(x, r);
  }

  // Second loop: x = BlockMix(x XOR V[Integerify(x)])
  for (var i = 0; i < N; i++) {
    final j = _integerify(x, r) % N;
    final vj = v[j];
    for (var k = 0; k < blockSize; k++) {
      x[k] ^= vj[k];
    }
    x = _blockMix(x, r);
  }

  return x;
}

/// BlockMix function (strict alignment RFC 7914 / golang x/crypto/scrypt)
///
/// Standard algorithm: X = B[2r-1], then for each i = 0..2r-1:
///   T = X XOR B[i]
///   X = Salsa20/8(T)
///   Y[i] = X
/// **Key**: The writing of output Y is **interleaved** (the expansion implementation of golang blockMix):
/// - Even block index 2k → Y[k] (output the first half [0.. r-1])
/// - Odd block index 2k+1 → Y[r + k] (output the second half [r.. 2r-1])
/// When r = 1, interleaving is equivalent to sequential writing; when r > 1, the two results are different, and interleaving must be used to write with
/// rclone/OpenList compatible.
Uint8List _blockMix(Uint8List block, int r) {
  final blockSize = 128 * r;
  assert(block.length == blockSize);

  // Initial X = last 64 bytes of block (B[2r-1])
  final x = Uint8List.fromList(block.sublist(block.length - 64, block.length));
  final y = Uint8List(blockSize);

  for (var i = 0; i < 2 * r; i++) {
    final start = i * 64;
    for (var j = 0; j < 64; j++) {
      x[j] ^= block[start + j];
    }
    final salsaOut = _salsa20Core8(x);
    x.setAll(0, salsaOut);
    // Interleave writing out (golang x/crypto/scrypt blockMix)
    if (i % 2 == 0) {
      final k = i ~/ 2;
      y.setRange(k * 64, k * 64 + 64, x);
    } else {
      final k = (i - 1) ~/ 2;
      y.setRange((k + r) * 64, (k + r) * 64 + 64, x);
    }
  }

  return y;
}

/// Integerify: Take the first 8 bytes of the last 64-byte sub-block B[2r-1], interpret them in
/// little-endian order as an unsigned 64-bit integer, and use it as the V array subscript of ROMix.
///
/// Strict alignment RFC 7914/golang `integer()`: Read 2 uint32s (= 8 bytes from the 64th byte from
/// the last end of the block) at `j = (2*r - 1) * 16` uint32s, i.e. offset `(2*r - 1) * 64 =
/// block.length - 64`. This is the **lowest 64 bits** of B[2r-1]; only the low log2(N) bits are
/// involved when modulo a power of 2 N, equivalent to "B[2r-1] global little-endian integer mod N"
/// of RFC. Note: You cannot read the last 8 bytes of the entire block (that's the upper 8 bytes of
/// the subblock).
int _integerify(Uint8List block, int r) {
  final offset = (2 * r - 1) * 64; // = block.length - 64
  final low = block[offset] |
      (block[offset + 1] << 8) |
      (block[offset + 2] << 16) |
      (block[offset + 3] << 24);
  final high = block[offset + 4] |
      (block[offset + 5] << 8) |
      (block[offset + 6] << 16) |
      (block[offset + 7] << 24);
  return low | (high << 32);
}

/// ============================================================ HKDF (HMAC-based Key Derivation
/// Function) ============================================================

/// HKDF-SHA256 Key derivation
///
/// Used to split multiple subkeys from a Scrypt-derived master key. In rclone crypt, Scrypt has
/// directly derived 64 bytes (the first 32 file names + the last 32 contents), but in some
/// scenarios HKDF is still required for additional derivation.
class Hkdf {
  final Uint8List _prk;

  Hkdf._(this._prk);

  /// HKDF-Extract: Derive pseudo-random keys from inputKeyingMaterial + salt
  factory Hkdf.extract({
    required List<int> inputKeyingMaterial,
    List<int>? salt,
  }) {
    final hmac = crypto.Hmac(crypto.sha256, salt ?? Uint8List(32));
    final prk = hmac.convert(inputKeyingMaterial).bytes;
    return Hkdf._(Uint8List.fromList(prk));
  }

  /// HKDF-Expand: Derive an output key of specified length from a pseudo-random key
  Uint8List expand(int length, {List<int>? info}) {
    final hashLen = 32; // SHA256 Output length
    final n = (length / hashLen).ceil();
    if (n > 255) {
      throw ArgumentError('HKDF-Expand output length too large');
    }

    final okm = BytesBuilder();
    var previous = <int>[];

    for (var i = 1; i <= n; i++) {
      final hmac = crypto.Hmac(crypto.sha256, _prk);
      final input = <int>[
        ...previous,
        if (info != null) ...info,
        i,
      ];
      final output = hmac.convert(input).bytes;
      okm.add(output);
      previous = output;
    }

    final result = okm.toBytes();
    return result.sublist(0, length);
  }
}

/// ============================================================ rclone crypt key derivation
/// (convenience function) ==========================================================

/// rclone crypt derived key collection
///
/// Corresponds to the three fields of dataKey / nameKey / nameTweak of rclone `Cipher`.
class RcloneDerivedKeys {
  /// Content encryption key (32 bytes, NACL SecretBox XSalsa20-Poly1305)
  final Uint8List dataKey;

  /// Filename encryption key (32 bytes, AES-256, for EME wide block encryption)
  final Uint8List nameKey;

  /// EME tweak (16 bytes)
  ///
  /// EME Use it for "sector number"-style randomization: the same plaintext + the same tweak must
  /// get the same ciphertext, which is exactly what rclone needs (the file name must be
  /// deterministically encrypted, otherwise it cannot be searched by name).
  final Uint8List nameTweak;

  /// Compatible with old field names (filename encryption keys)
  Uint8List get filenameKey => nameKey;

  RcloneDerivedKeys({
    required this.dataKey,
    required this.nameKey,
    required this.nameTweak,
  });
}

/// Key derivation result caching
///
/// Scrypt(N=16384, r=8, p=1) has considerable overhead on pure Dart (no native acceleration). When
/// listing a directory, nameKey must be used for each file name rendered and must not be derived
/// repeatedly.
final Map<String, RcloneDerivedKeys> _keyCache = {};

/// Clear the key derivation cache (called when the safe is locked, or the password/salt is changed)
void clearDerivedKeyCache() => _keyCache.clear();

/// The key for the key derivation cache.
///
/// The extraction function is **intentional**: the cache key is composed of "password length +
/// password + salt", and if it is written in literal terms, once someone changes the format
/// somewhere, the preheating will silently fail (no error is reported, just a wasted Scrypt
/// calculation - that is the most expensive step).
String derivedKeyCacheKey(String password, String? salt) =>
    '${password.length}:$password\x00${salt ?? ''}';

/// Whether the derivation of (password, salt) is already cached.
bool hasDerivedKeys(String password, {String? salt}) =>
    _keyCache.containsKey(derivedKeyCacheKey(password, salt));

/// Register the derived results calculated elsewhere into the cache.
///
/// Purpose: Scrypt cold start takes 700~800 ms (actual measurement) on pure Dart. Put it into the
/// isolate and then backfill it. After that, the main isolate synchronization structure
/// `RcloneCrypt` can hit the cache (actual measurement ~16 µs), thus avoiding the UI being stuck
/// when unlocking.
void putDerivedKeysIntoCache(
  String password, {
  String? salt,
  required RcloneDerivedKeys keys,
}) {
  _keyCache[derivedKeyCacheKey(password, salt)] = keys;
}

/// Derive rclone crypt key from password and salt
///
/// Strict alignment rclone `Cipher.Key()`:
/// - Password/salt **UTF-8** Get bytes
/// - When the salt is empty, use rclone's built-in [defaultSaltBytes] instead
/// - scrypt(N=16384, r=8, p=1, keyLen=80)
/// - Segmentation: dataKey = [0,32), nameKey = [32,64), nameTweak = [64,80)
RcloneDerivedKeys deriveRcloneKeys(String password, {String? salt}) {
  final cacheKey = derivedKeyCacheKey(password, salt);
  final cached = _keyCache[cacheKey];
  if (cached != null) return cached;

  // rclone uses []byte(password), which is UTF-8 bytes.
  // CodeUnits cannot be used - non-ASCII passwords such as Chinese will give UTF-16 code units, which is inconsistent with rclone.
  final passwordBytes = Uint8List.fromList(utf8.encode(password));

  // rclone: Use built-in defaultSalt when salt is empty, instead of empty byte array.
  final Uint8List saltBytes;
  if (salt != null && salt.isNotEmpty) {
    saltBytes = Uint8List.fromList(utf8.encode(salt));
  } else {
    saltBytes = Uint8List.fromList(defaultSaltBytes);
  }

  final derived = scrypt(
    passwordBytes,
    saltBytes,
    N: scryptN,
    r: scryptR,
    p: scryptP,
    keyLength: scryptKeyLength, // 80
  );

  final keys = RcloneDerivedKeys(
    dataKey: Uint8List.fromList(derived.sublist(0, keyLengthData)),
    nameKey: Uint8List.fromList(
      derived.sublist(keyLengthData, keyLengthData + keyLengthFilename),
    ),
    nameTweak: Uint8List.fromList(
      derived.sublist(
        keyLengthData + keyLengthFilename,
        keyLengthData + keyLengthFilename + keyLengthNameTweak,
      ),
    ),
  );

  _keyCache[cacheKey] = keys;
  return keys;
}
