/// Random reading of remote encrypted files (client decryption)
///
/// Mirror the content decryption logic of [CryptFile], but the ciphertext comes from the remote
/// backend (rclone crypt file on SFTP / WebDAV / SMB / FTP): Use [RemoteClient.downloadRange] to
/// pull the ciphertext interval in blocks to a local temporary file, and then use the client key to
/// decrypt locally, thus supporting random reading (seek) of "decoding while fetching".
///
/// v1 read-only: only reads, no remote writing.
library;

import 'dart:io';
import 'package:pinenacl/api.dart';
import 'package:pinenacl/src/authenticated_encryption/secret.dart';
import '../remote/remote_client.dart';
import '../webdav_debug_log.dart';
import 'rclone_crypt.dart';

class RemoteCryptFile {
  /// Server-side ciphertext file path
  final String _serverPath;
  final RcloneCrypt _crypt;
  final RemoteClient _client;

  RcloneFileHeader? _header;
  int _decryptedSize = 0;
  bool _isOpen = false;

  /// The total size of ciphertext (fetched once and cached when [open]).
  ///
  /// ⚠️ Previously [read] called `client.getFileSize()` every time - the streaming server was
  /// divided into 64KB chunks, which equals **one more network round trip for every 64KB**
  /// (getFileSize + downloadRange 2 times in total). When playing a video of several hundred MB,
  /// the number of round-trips is thousands. The actual measurement shows that "the playback page
  /// is entered but the speed is almost unchanged." The size of the ciphertext will not change
  /// during playback, it will just be cached.
  int _encSize = 0;

  RemoteCryptFile._(this._serverPath, this._crypt, this._client);

  /// Open remote encrypted file (download file header and parse nonce/plaintext size)
  static Future<RemoteCryptFile> open(
    String serverPath,
    RcloneCrypt crypt,
    RemoteClient client,
  ) async {
    final file = RemoteCryptFile._(serverPath, crypt, client);
    await file._open();
    return file;
  }

  Future<void> _open() async {
    // Download 32-byte file header (magic + nonce)
    final tmp = _tmpFilePath();
    try {
      await _client.downloadRange(_serverPath, tmp, 0, fileHeaderSize);
    } catch (e) {
      await _safeDelete(tmp);
      rethrow;
    }
    final head = await File(tmp).readAsBytes();
    await _safeDelete(tmp);
    if (head.length < fileHeaderSize) {
      throw FormatException('Remote encrypted file header is incomplete: ${head.length} bytes');
    }
    _header = RcloneFileHeader.parse(head);
    final encSize = await _resolveEncryptedSize();
    _encSize = encSize;
    _decryptedSize = calculateDecryptedSize(encSize);
    _isOpen = true;
  }

  /// Determine the total size of the ciphertext.
  ///
  /// ⚠️ Don’t just trust `client.getFileSize()`: some backends (OpenList 302 mode / some WebDAV
  /// implementations) return **-1 or 0** for it, so `calculateDecryptedSize` gets 0, and the
  /// streaming server directly responds with 404 - manifesting as "the playback page can be
  /// entered, the picture is black, and there is zero download". Take a look at **Parent Directory
  /// Enumeration**: The enumeration path has been verified by the browsing page and is available,
  /// and its `size` is the ciphertext size.
  Future<int> _resolveEncryptedSize() async {
    final direct = await _client.getFileSize(_serverPath);
    if (direct > fileHeaderSize) return direct;

    final idx = _serverPath.lastIndexOf('/');
    if (idx <= 0) return direct;
    final parent = _serverPath.substring(0, idx);
    final name = _serverPath.substring(idx + 1);
    WebdavDebugLog.log(
        'Remote encryption getFileSize is invalid ($direct), fallback to parent directory enumeration: $_serverPath');
    try {
      final items = await _client.listDirectory(parent);
      for (final it in items) {
        if (it.path == _serverPath || it.name == name) {
          if (it.size > fileHeaderSize) {
            WebdavDebugLog.log('Remote encryption: Parent directory enumeration to obtain ciphertext size = ${it.size}');
            return it.size;
          }
        }
      }
      WebdavDebugLog.log('Remote Encryption Parent directory enumeration did not find the entry: $name');
    } catch (e) {
      WebdavDebugLog.log('Remote encryption parent directory enumeration failed: $e');
    }
    return direct;
  }

  /// Decrypted file size
  int get length => _decryptedSize;

  /// Is the file open?
  bool get isOpen => _isOpen;

  /// Read plaintext data of specified length from specified offset
  ///
  /// [offset] Plain text offset (starting from 0), [length] Number of bytes to read (default reads
  /// to end of file).
  Future<Uint8List> read(int offset, [int? length]) async {
    _ensureOpen();

    var readLength = length;
    if (readLength == null || offset + readLength > _decryptedSize) {
      readLength = _decryptedSize - offset;
    }
    if (readLength <= 0 || offset >= _decryptedSize) {
      return Uint8List(0);
    }

    final startBlock = offset ~/ cryptBlockSize;
    final endBlock = (offset + readLength - 1) ~/ cryptBlockSize;
    final encStart =
        fileHeaderSize + startBlock * (cryptBlockSize + blockOverhead);
    var encEnd =
        fileHeaderSize + (endBlock + 1) * (cryptBlockSize + blockOverhead);

    // The last block may be less than a whole block: crop it to the actual encrypted size to avoid out-of-bounds downloading.
    final encSize = _encSize > fileHeaderSize
        ? _encSize
        : await _client.getFileSize(_serverPath);
    if (encSize > fileHeaderSize && encEnd > encSize) encEnd = encSize;
    if (encEnd <= encStart) return Uint8List(0);

    // Pull the ciphertext range covering all required blocks at once (much less than "one request per block");
    // Temporary files are reused on an instance basis (see [_reusableTmpPath]) and are deleted when closed.
    final tmp = await _reusableTmpPath();
    await _client.downloadRange(_serverPath, tmp, encStart, encEnd - encStart);
    final encBytes = await File(tmp).readAsBytes();

    final result = BytesBuilder();
    const blockLen = cryptBlockSize + blockOverhead;
    for (var blockIndex = startBlock; blockIndex <= endBlock; blockIndex++) {
      final blockOffsetInBuffer = (blockIndex - startBlock) * blockLen;
      final avail = encBytes.length - blockOffsetInBuffer;
      if (avail <= 0) break;
      // ⚠️ Only `blockLen` bytes are taken from each block (the last block may be less than the whole block, so take avail).
      // Do not fetch "to the end of the buffer" - if there are multiple blocks, subsequent blocks will be eaten together, causing decryption to fail.
      final take = avail < blockLen ? avail : blockLen;
      final blockData = Uint8List.sublistView(
        encBytes,
        blockOffsetInBuffer,
        blockOffsetInBuffer + take,
      );
      final plainBlock = _decryptBlock(blockData, blockIndex);

      final blockStart = blockIndex * cryptBlockSize;
      final blockEnd = blockStart + plainBlock.length;
      final copyStart = offset > blockStart ? offset - blockStart : 0;
      final copyEnd = (offset + readLength) < blockEnd
          ? (offset + readLength) - blockStart
          : plainBlock.length;
      if (copyEnd > copyStart) {
        result.add(plainBlock.sublist(copyStart, copyEnd));
      }
    }
    return result.toBytes();
  }

  /// Decrypt a single block. rclone block format: `ciphertext + tag(16)`, nonce is derived from
  /// "file header nonce + blockIndex" (exactly the same as [CryptFile]).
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

  Future<void> close() async {
    _isOpen = false;
    final tmp = _openTmpPath;
    _openTmpPath = null;
    if (tmp != null) await _safeDelete(tmp);
  }

  void _ensureOpen() {
    if (!_isOpen) {
      throw StateError('File is not open');
    }
  }

  String _tmpFilePath() {
    final dir = Directory.systemTemp.path;
    return '$dir/z3nf113_rc_${DateTime.now().microsecondsSinceEpoch}_'
        '${identityHashCode(this)}.bin';
  }

  /// Temporary ciphertext buffer file path reused by each instance (lazy creation, deleted when
  /// close).
  ///
  /// Previously, each read was "create temporary file → download → read back → delete", which
  /// resulted in 4 more file system calls/reads; each range request on the streaming start path had
  /// to go through it again. Change to instance level to reuse the same file, retaining only one
  /// disk round trip (limited by the RemoteClient interface, in-memory range downloads need to
  /// change all protocol clients, postponed).
  String? _openTmpPath;

  Future<String> _reusableTmpPath() async {
    return _openTmpPath ??= _tmpFilePath();
  }

  Future<void> _safeDelete(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }
}
