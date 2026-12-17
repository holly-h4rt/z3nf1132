/// Random reading and writing of encrypted files
///
/// Based on the rclone crypt format, it supports random access (seek) file reading and writing.
/// Automatically decrypts when reading and automatically encrypts when writing.
library;

import 'dart:io';
import 'package:pinenacl/api.dart';
import 'package:pinenacl/src/authenticated_encryption/secret.dart';
import 'rclone_crypt.dart';

/// Encrypted file opening mode
enum CryptFileMode {
  /// read-only mode
  read,

  /// Write-only mode (overwrite original content)
  write,

  /// Append mode (append at the end of the file)
  append,
}

/// Encrypted files (supports random access reading and writing)
///
/// ## Usage example
///
/// ```dart // Read encrypted file final file = CryptFile.open('/path/to/encrypted.bin', crypt,
/// mode: CryptFileMode.read); final data = await file.read(0, 1024); // Read 1024 bytes from offset
/// 0 await file.close();
///
/// // Write encrypted file final file = CryptFile.open('/path/to/encrypted.bin', crypt, mode:
/// CryptFileMode.write); await file.write(0, plainData); // Write data from offset 0 await
/// file.close(); ```
class CryptFile {
  final String _path;
  final RcloneCrypt _crypt;
  final CryptFileMode _mode;
  late RandomAccessFile _raf;

  RcloneFileHeader? _header;
  int _decryptedSize = 0;
  bool _isOpen = false;

  CryptFile._(this._path, this._crypt, this._mode);

  /// Open encrypted file
  static Future<CryptFile> open(
    String path,
    RcloneCrypt crypt, {
    CryptFileMode mode = CryptFileMode.read,
  }) async {
    final file = CryptFile._(path, crypt, mode);
    await file._open();
    return file;
  }

  Future<void> _open() async {
    switch (_mode) {
      case CryptFileMode.read:
        _raf = await File(_path).open(mode: FileMode.read);
        await _readHeader();
        break;
      case CryptFileMode.write:
        _raf = await File(_path).open(mode: FileMode.write);
        // Write new file header
        _header = RcloneFileHeader.create();
        await _raf.writeFrom(_header!.toBytes());
        _decryptedSize = 0;
        break;
      case CryptFileMode.append:
        _raf = await File(_path).open(mode: FileMode.append);
        // Read existing file header
        final length = await _raf.length();
        if (length >= fileHeaderSize) {
          await _raf.setPosition(0);
          await _readHeader();
        } else {
          // File is too small, create new file header and write
          _header = RcloneFileHeader.create();
          await _raf.setPosition(0);
          await _raf.writeFrom(_header!.toBytes());
          _decryptedSize = 0;
        }
        break;
    }
    _isOpen = true;
  }

  Future<void> _readHeader() async {
    await _raf.setPosition(0);
    final headerBytes = await _raf.read(fileHeaderSize);
    _header = RcloneFileHeader.parse(headerBytes);

    // Calculate decrypted file size
    final encryptedSize = await _raf.length();
    _decryptedSize = calculateDecryptedSize(encryptedSize);
  }

  /// Get decrypted file size
  int get length => _decryptedSize;

  /// Get the encrypted file size
  Future<int> get encryptedLength async => _raf.length();

  /// Is the file open?
  bool get isOpen => _isOpen;

  /// Read plaintext data of specified length from specified offset
  ///
  /// [offset] Plain text offset (starting from 0) [length] Number of bytes to read (default reads
  /// to end of file)
  Future<Uint8List> read(int offset, [int? length]) async {
    _ensureOpen();
    if (_mode == CryptFileMode.write) {
      throw StateError('Cannot read from file opened in write mode');
    }

    // Calculate actual read length
    var readLength = length;
    if (readLength == null || offset + readLength > _decryptedSize) {
      readLength = _decryptedSize - offset;
    }
    if (readLength <= 0) {
      return Uint8List(0);
    }

    // Calculate the block range that needs to be read
    final startBlock = offset ~/ cryptBlockSize;
    final endBlock = (offset + readLength - 1) ~/ cryptBlockSize;

    final result = BytesBuilder();

    for (var blockIndex = startBlock; blockIndex <= endBlock; blockIndex++) {
      // Calculate the position of the block in the ciphertext
      final blockOffsetInEncrypted = fileHeaderSize + blockIndex * (cryptBlockSize + blockOverhead);
      final blockSize = cryptBlockSize + blockOverhead;

      // Read the ciphertext of the block
      await _raf.setPosition(blockOffsetInEncrypted);
      final blockData = await _raf.read(blockSize);

      // Decrypt the block
      final plainBlock = _decryptBlock(blockData, blockIndex);

      // Calculate the data range that needs to be fetched from this block
      final blockStart = blockIndex * cryptBlockSize;
      final blockEnd = blockStart + plainBlock.length;

      final copyStart = offset > blockStart ? offset - blockStart : 0;
      final copyEnd = (offset + readLength) < blockEnd ? (offset + readLength) - blockStart : plainBlock.length;

      if (copyEnd > copyStart) {
        result.add(plainBlock.sublist(copyStart, copyEnd));
      }
    }

    return result.toBytes();
  }

  /// Decrypt a single block
  ///
  /// rclone block format: `ciphertext + tag(16)`. The nonce **is not in the block**, but is derived
  /// from "file header nonce + blockIndex".
  Uint8List _decryptBlock(Uint8List blockData, int blockIndex) {
    if (blockData.length < blockOverhead) {
      throw FormatException('Invalid encrypted block size: ${blockData.length}');
    }
    final header = _header;
    if (header == null) {
      throw StateError('File header not initialized; cannot determine block nonce');
    }

    final nonce = deriveBlockNonce(header.nonce, blockIndex);

    return Uint8List.fromList(
      SecretBox(_crypt.derivedKeys.dataKey).decrypt(
        ByteList(blockData),
        nonce: nonce,
      ),
    );
  }

  /// Write plaintext data from specified offset (automatic encryption, block-level
  /// read-modify-write)
  ///
  /// [offset] Plain text offset (starting from 0); [data] Plain text data to be written. Semantics:
  /// Overwriting and writing from [offset], the plaintext length of the file after writing is
  /// exactly `offset + data.length` (consistent with the old implementation: the old implementation
  /// re-encrypts `[0..offset)` + data as a whole and writes it back, and the excess part is
  /// truncated).
  ///
  /// Performance: rclone crypt The nonce of each block is derived from "file header nonce + block
  /// number". Blocks are independent of each other, so modifying the content after [offset..] only
  /// requires rewriting the affected block. The old implementation will read all `[0..offset)` into
  /// memory and re-encrypt and rewrite the entire file. The larger the file, the more memory and IO
  /// will explode.
  ///
  /// ⚠️ Platform differences (important): append mode handle writing always falls in EOF on Android
  /// (O_APPEND), setPosition only affects reading; positioning writing on Windows is respected.
  /// Therefore, it is divided according to the mode: write mode performs positioning writing;
  /// append mode only performs "pure tail append" sequential writing, and the rest is atomically
  /// replaced after rebuilding the temporary file.
  Future<void> write(int offset, List<int> data) async {
    _ensureOpen();
    if (_mode == CryptFileMode.read) {
      throw StateError('Cannot write to file opened in read mode');
    }

    if (data.isEmpty) return;

    final header = _header;
    if (header == null) {
      throw StateError('File header not initialized; cannot determine block nonce');
    }

    final plainData = Uint8List.fromList(data);
    final oldPlainLen = _decryptedSize;

    // When the offset exceeds the length of the existing plaintext, it is processed as append (consistent with the read clamping behavior of the old implementation)
    final effectiveOffset = offset > oldPlainLen ? oldPlainLen : offset;
    final newPlainLen = effectiveOffset + plainData.length;
    final newBlockCount = (newPlainLen + cryptBlockSize - 1) ~/ cryptBlockSize;
    final firstChanged = effectiveOffset ~/ cryptBlockSize;

    // 1. First generate new ciphertext for all affected blocks in memory (splicing old block headers requires _raf to still be readable)
    final changedCount = newBlockCount - firstChanged;
    final newBlocks = List<Uint8List>.filled(changedCount, Uint8List(0));
    final secretBox = SecretBox(_crypt.derivedKeys.dataKey);
    for (var i = 0; i < changedCount; i++) {
      final blockIndex = firstChanged + i;
      newBlocks[i] = await _encryptBlock(
        header, secretBox, blockIndex,
        effectiveOffset, plainData, newPlainLen,
      );
    }

    if (_mode == CryptFileMode.write) {
      // write mode: FileMode.write handle supports positioned writes (O_TRUNC already occurs when open)
      for (var i = 0; i < changedCount; i++) {
        final blockIndex = firstChanged + i;
        await _raf.setPosition(
            fileHeaderSize + blockIndex * (cryptBlockSize + blockOverhead));
        await _raf.writeFrom(newBlocks[i]);
      }
      await _truncateToNewLayout(newBlockCount, newPlainLen);
      _decryptedSize = newPlainLen;
      return;
    }

    // append mode
    final pureAppend = effectiveOffset == oldPlainLen &&
        oldPlainLen % cryptBlockSize == 0;
    if (pureAppend) {
      // Pure tail append: all new blocks follow existing ciphertext, and sequential writes naturally fall into EOF.
      // First locate EOF: Windows append writes according to the current position; Android O_APPEND has no effect.
      await _raf.setPosition(await _raf.length());
      for (final block in newBlocks) {
        await _raf.writeFrom(block);
      }
      _decryptedSize = newPlainLen;
      return;
    }

    // Middle write/end residual block extension: O_APPEND Positioned write unavailable → Replace after temporary file reconstruction
    await _rebuildViaTempFile(header, firstChanged, newBlocks, newPlainLen);
  }

  /// Generate new ciphertext (cipher+tag) for block [blockIndex].
  ///
  /// If the block header is located before the overwriting start point (the first block written
  /// across blocks), the corresponding prefix splicing is decoded from the old ciphertext.
  Future<Uint8List> _encryptBlock(
    RcloneFileHeader header,
    SecretBox secretBox,
    int blockIndex,
    int effectiveOffset,
    Uint8List plainData,
    int newPlainLen,
  ) async {
    final blockPlainStart = blockIndex * cryptBlockSize;
    final blockPlainLen = (cryptBlockSize < newPlainLen - blockPlainStart)
        ? cryptBlockSize
        : newPlainLen - blockPlainStart;
    final newBlockPlain = Uint8List(blockPlainLen);

    final headKeepLen = effectiveOffset > blockPlainStart
        ? (effectiveOffset - blockPlainStart < blockPlainLen
            ? effectiveOffset - blockPlainStart
            : blockPlainLen)
        : 0;
    if (headKeepLen > 0) {
      final oldBlockPlain =
          _decryptBlock(await _readEncryptedBlock(blockIndex), blockIndex);
      newBlockPlain.setRange(0, headKeepLen, oldBlockPlain);
    }
    final dataStart = blockPlainStart + headKeepLen - effectiveOffset;
    if (dataStart < plainData.length) {
      final copyLen = blockPlainLen - headKeepLen < plainData.length - dataStart
          ? blockPlainLen - headKeepLen
          : plainData.length - dataStart;
      newBlockPlain.setRange(headKeepLen, headKeepLen + copyLen, plainData, dataStart);
    }

    // Encrypt with the nonce derived from the block (pinenacl returns nonce+cipher+tag, with the nonce removed)
    final blockNonce = deriveBlockNonce(header.nonce, blockIndex);
    final sealed = secretBox.encrypt(newBlockPlain, nonce: blockNonce);
    return Uint8List.fromList(sealed.sublist(secretBoxNonceLength));
  }

  /// Truncate ciphertext files to new block layout when length changes
  Future<void> _truncateToNewLayout(int newBlockCount, int newPlainLen) async {
    final lastPlainLen = newPlainLen - (newBlockCount - 1) * cryptBlockSize;
    final newEncLen = fileHeaderSize +
        (newBlockCount - 1) * (cryptBlockSize + blockOverhead) +
        lastPlainLen +
        blockOverhead;
    final curEncLen = await _raf.length();
    if (curEncLen != newEncLen) {
      await _raf.truncate(newEncLen);
    }
  }

  /// The rebuild path on write cannot be located in append mode: temporary file = header +
  /// unchanged blocks (streamed copy from old file) + new blocks → atomic replacement. Memory usage
  /// O (new block), zero re-encryption of unchanged prefix, zero plaintext resident.
  Future<void> _rebuildViaTempFile(
    RcloneFileHeader header,
    int firstChanged,
    List<Uint8List> newBlocks,
    int newPlainLen,
  ) async {
    final tmpPath = '$_path.zw';
    await _raf.close();

    final oldRaf = await File(_path).open(mode: FileMode.read);
    final tmpRaf = await File(tmpPath).open(mode: FileMode.write);
    try {
      await tmpRaf.writeFrom(header.toBytes());
      // Streaming copy of unchanged blocks [0, firstChanged)
      final preservedEnd =
          fileHeaderSize + firstChanged * (cryptBlockSize + blockOverhead);
      await oldRaf.setPosition(fileHeaderSize);
      var copied = fileHeaderSize;
      final chunk = Uint8List(1 << 20);
      while (copied < preservedEnd) {
        final n =
            (preservedEnd - copied < chunk.length) ? preservedEnd - copied : chunk.length;
        final bytes = await oldRaf.read(n);
        if (bytes.isEmpty) break;
        await tmpRaf.writeFrom(bytes);
        copied += bytes.length;
      }
      for (final block in newBlocks) {
        await tmpRaf.writeFrom(block);
      }
    } finally {
      await oldRaf.close();
      await tmpRaf.close();
    }

    // Atomic replacement (rename will fail when the target is occupied on Windows, delete first and then replace)
    final tmpFile = File(tmpPath);
    try {
      await tmpFile.rename(_path);
    } catch (_) {
      await File(_path).delete();
      await tmpFile.rename(_path);
    }
    _raf = await File(_path).open(mode: FileMode.append);
    _decryptedSize = newPlainLen;
  }

  /// Read the [blockIndex]th ciphertext block (cipher+tag)
  Future<Uint8List> _readEncryptedBlock(int blockIndex) async {
    final blockSize = cryptBlockSize + blockOverhead;
    await _raf.setPosition(fileHeaderSize + blockIndex * blockSize);
    final blockData = await _raf.read(blockSize);
    if (blockData.length < blockOverhead) {
      throw FormatException('Invalid encrypted block size: ${blockData.length}');
    }
    return Uint8List.fromList(blockData);
  }

  /// Flush buffer
  Future<void> flush() async {
    _ensureOpen();
    await _raf.flush();
  }

  /// close file
  Future<void> close() async {
    if (_isOpen) {
      try {
        await _raf.flush();
      } catch (_) {
        // flush may fail on some platforms, ignore and continue shutdown
      }
      try {
        await _raf.close();
      } catch (_) {
        // Ignore shutdown errors
      }
      _isOpen = false;
    }
  }

  void _ensureOpen() {
    if (!_isOpen) {
      throw StateError('File is not open');
    }
  }
}
