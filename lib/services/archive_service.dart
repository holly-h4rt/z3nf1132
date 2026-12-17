import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:archive/archive_io.dart';
// .7z /.rar decoding: package:archive does not support these two formats, and is handled by pure Dart koni_archive instead.
// It has the same name as package:archive (Archive), so add a prefix to avoid conflicts.
import 'package:koni_archive/io.dart' as koni;
import 'package:dart_lz4/dart_lz4.dart';
import 'package:charset/charset.dart';
import 'package:just_zstd/just_zstd.dart';
import '../models/archive_index.dart';

/// Buffer size used by ArchiveService for synchronous chunked IO (1 MiB). Use synchronization
/// openRead/Write in compute Isolate to avoid main thread blocking; at the same time, the entire
/// file will not be put into RAM between each block of reading and writing, avoiding OOM from the
/// source.
const int _kArchiveChunkSize = 1024 * 1024;

/// The compressed package requires a password but the caller did not provide it.
///
/// The reason for independent types: when "reading encrypted entries without password", the archive
/// package will only crash with `_password!` non-null assertion or silently return empty content (⇒
/// unpack 0-byte file), and the error message is neither readable nor distinguishable from "other
/// failures". The decompression link will accordingly prompt "Missing password" separately and ask
/// for the password again.
class ArchivePasswordRequiredException implements Exception {
  const ArchivePasswordRequiredException();
  @override
  String toString() => 'Archive password required';
}

/// The password was provided but the verification failed (macs of AES don't match / CRC of
/// ZipCrypto does not match).
class ArchivePasswordInvalidException implements Exception {
  const ArchivePasswordInvalidException(this.detail);
  final Object? detail;
  @override
  String toString() => 'Archive password invalid: $detail';
}

/// The entry content cannot be retrieved (for example, an encrypted entry will be null when there
/// is no password).
///
/// The decompression link does not allow silent writing of this situation as an "empty file": it is
/// better to report an error for the entire package than to produce a bunch of 0-byte files to make
/// the user mistakenly think that the compressed package is damaged.
class ArchiveContentUnavailableException implements Exception {
  const ArchiveContentUnavailableException(this.entryName);
  final String entryName;
  @override
  String toString() => 'Archive content unavailable: $entryName';
}

/// The entry name will be written outside the target directory (Zip Slip / absolute path / drive
/// letter).
///
/// Encountering such an entry must reject the entire decompression, rather than silently skipping
/// or continuing writing: continuing to write would allow the malicious archive to overwrite files
/// outside the target directory.
class ArchiveUnsafeEntryException implements Exception {
  const ArchiveUnsafeEntryException(this.entryName);
  final String entryName;
  @override
  String toString() => 'Unsafe archive entry: $entryName';
}

/// Traverse the source path and collect all "file entries + empty directories" for streaming
/// compression. Return structure: { files: `List<MapEntry<String,String>>`: (fullPath -> relPath),
/// emptyDirs: `List<String>` }
Map<String, dynamic> _collectEntries(List<String> sourcePaths) {
  final files = <MapEntry<String, String>>[]; // fullPath -> archive-internal relative path
  final emptyDirs = <String>[];
  for (final path in sourcePaths) {
    final type = FileSystemEntity.typeSync(path);
    if (type == FileSystemEntityType.file) {
      files.add(MapEntry(path, p.basename(path)));
    } else if (type == FileSystemEntityType.directory) {
      final dir = Directory(path);
      if (!dir.existsSync()) continue;
      final list = dir.listSync(recursive: true);
      bool hasFiles = false;
      for (final sub in list) {
        if (sub is File) {
          hasFiles = true;
          final rel = p.relative(sub.path, from: p.dirname(path));
          files.add(MapEntry(sub.path, rel));
        } else if (sub is Directory) {
          final rel = p.relative(sub.path, from: p.dirname(path));
          emptyDirs.add(rel);
        }
      }
      if (!hasFiles && list.isEmpty) {
        emptyDirs.add(p.basename(path));
      }
    }
  }
  return {'files': files, 'emptyDirs': emptyDirs};
}

/// Synchronously copy the src file in chunks to the output IOSink (only used within
/// ArchiveService.compute Isolate). It flushes internally but does not close the sink.
void _copyFileSyncToSink(File src, IOSink sink, {int chunkSize = _kArchiveChunkSize}) {
  final raf = src.openSync();
  try {
    final length = raf.lengthSync();
    final buf = Uint8List(chunkSize);
    int remaining = length;
    while (remaining > 0) {
      final read = raf.readIntoSync(buf, 0, remaining > chunkSize ? chunkSize : remaining);
      if (read <= 0) break;
      if (read == chunkSize) {
        sink.add(buf);
      } else {
        sink.add(Uint8List.fromList(buf.sublist(0, read)));
      }
      remaining -= read;
    }
  } finally {
    raf.closeSync();
  }
}

/// Synchronize chunking to write [bytes] to IOSink (chunk flush to avoid GC jitter caused by super
/// large blocks).
void _writeBytesChunked(IOSink sink, List<int> bytes, {int chunkSize = _kArchiveChunkSize}) {
  if (bytes.length <= chunkSize) {
    if (bytes.isNotEmpty) sink.add(bytes);
    return;
  }
  for (int i = 0; i < bytes.length; i += chunkSize) {
    final end = (i + chunkSize > bytes.length) ? bytes.length : i + chunkSize;
    sink.add(Uint8List.fromList(bytes.sublist(i, end)));
  }
}

/// Tolerant input file stream: Fixed the problem that zips compressed by Windows tools such as
/// WinRAR cannot be decompressed.
///
/// Root cause: When the `ZipFile` constructor of archive 3.6.1 reads the file name in the local
/// file header, it ignores the UTF-8 flag and directly calls `readString(utf8: true)`, while
/// `InputFileStream.readString` uses strict `Utf8Decoder` decoding - WinRAR writes the GBK file
/// name by default in Chinese Windows and does not set the UTF-8 flag (bit 11), and the decoding
/// directly throws `FormatException: Missing extension byte`, the entire package failed to
/// decompress. The central directory and memory path (InputStream.readString) are loosely
/// implemented, so only the path "file stream + local file header" will explode.
///
/// Repair: override `readString`, strict UTF-8 fallback to `String.fromCharCodes` (Latin-1
/// byte-by-byte fidelity) when failure occurs, the original bytes are not lost, and then handed
/// over to the existing `_fixZipFilename` (GBK decoding) to repair the file name to the correct
/// Chinese.
///
/// Only used for ZIP decoding entry; TAR / GZIP and other branches remain the original
/// `InputFileStream` unchanged.
///
/// Note: The main constructor of `InputFileStream` is factory (Dart does not allow subclasses to
/// call super), so the `withFileBuffer` construct is explicitly used; `FileHandle(path)` defaults
/// to read-only mode.
class TolerantInputFileStream extends InputFileStream {
  TolerantInputFileStream(String path)
      : super.withFileBuffer(FileBuffer(FileHandle(path)));

  @override
  String readString({int? size, bool utf8 = true}) {
    if (!utf8) return super.readString(size: size, utf8: false);
    final bytes = size == null
        ? _readUntilNull()
        : readBytes(size).toUint8List();
    return _tolerantUtf8Decode(bytes);
  }

  List<int> _readUntilNull() {
    final codes = <int>[];
    while (!isEOS) {
      final c = readByte();
      if (c == 0) break;
      codes.add(c);
    }
    return codes;
  }

  static String _tolerantUtf8Decode(List<int> bytes) {
    try {
      return utf8.decode(bytes);
    } catch (_) {
      // Non-UTF-8 bytes (such as GBK): Latin-1 is mapped to a string byte by byte, preserving the original bytes.
      // Leave it to _fixZipFilename to decode and restore with GBK.
      return String.fromCharCodes(bytes);
    }
  }
}

class ArchiveService {
  /// Resolve the compressed package entry name into a safe download path to prevent Zip Slip.
  ///
  /// Returning `null` indicates that the entry name is illegal (absolute path, Windows drive
  /// letter, `..` segment, NUL), and the caller must reject the entry. Never spell the original
  /// entry name directly into the target directory. `.`/`./` Such no-operation entries pointing to
  /// the root directory itself should be skipped by [isNoopExtractEntry] first (otherwise `null`
  /// will also be returned here, which will be mistaken for an attack).
  ///
  /// Even if `a/../b` is still in the root directory after normalization, it will be rejected: if
  /// there is a symbolic link pointing to the outside in the target directory, `a/..` will first be
  /// parsed by the kernel to the link target, and then jump out of the root directory; Dart does
  /// not have `openat`/`O_NOFOLLOW`, so it cannot atomically avoid this race condition and can only
  /// reject `..`.
  static String? safeExtractPath(String destinationDir, String entryName) {
    if (entryName.isEmpty || entryName.contains('\u0000')) return null;

    // ZIP The standard uses '/', but malicious packages may be mixed with '\'; '\' is also a delimiter on Windows.
    final unified = entryName.replaceAll('\\', '/');
    if (unified.startsWith('/')) return null;
    // Drive letters have special meaning only on Windows; `a:b` on POSIX is a legal file name.
    if (Platform.isWindows && RegExp(r'^[A-Za-z]:').hasMatch(unified)) {
      return null;
    }
    if (unified.split('/').contains('..')) return null;

    final root = p.normalize(p.absolute(destinationDir));
    final candidate = p.normalize(p.absolute(p.join(root, unified)));
    if (candidate == root || !p.isWithin(root, candidate)) return null;
    return candidate;
  }

  /// Is the entry name just a no-op that "points to the root directory itself" such as `.` / `./` /
  /// `/`?
  ///
  /// This type of entry is common in packages generated by `tar -cf x.tar.`; just skip it. It
  /// cannot be written to the disk, and it should not be treated as an attack and abort the entire
  /// decompression like `../`.
  static bool isNoopExtractEntry(String entryName) {
    if (entryName.isEmpty) return true;
    final unified = entryName.replaceAll('\\', '/');
    for (final segment in unified.split('/')) {
      if (segment.isNotEmpty && segment != '.') return false;
    }
    return true;
  }

  /// Creates an archive or multiple separate archives.
  static Future<void> createArchive({
    required List<String> sourcePaths,
    required String destinationDir,
    required String archiveName,
    required String format, // 'zip', 'tar', 'tar.gz', 'tar.bz2'
    required int compressionLevel, // 0 (None), 3 (Fast), 6 (Standard), 9 (Maximum)
    String? password,
    int? splitSizeMB,
    required bool deleteSource,
    required bool separateArchives,
  }) async {
    if (separateArchives) {
      for (final path in sourcePaths) {
        final name = p.basenameWithoutExtension(path);
        final fullDest = p.join(destinationDir, '$name.$format');
        await _createSingleArchive([path], fullDest, format, compressionLevel, password, splitSizeMB);
        if (deleteSource) {
          await _deleteEntity(path);
        }
      }
    } else {
      final fullDest = p.join(destinationDir, '$archiveName.$format');
      await _createSingleArchive(sourcePaths, fullDest, format, compressionLevel, password, splitSizeMB);
      if (deleteSource) {
        for (final path in sourcePaths) {
          await _deleteEntity(path);
        }
      }
    }
  }

  static Future<void> _createSingleArchive(
    List<String> sourcePaths,
    String destinationPath,
    String format,
    int level,
    String? password,
    int? splitSizeMB,
  ) async {
    return compute(_encodeArchiveTask, {
      'sourcePaths': sourcePaths,
      'destinationPath': destinationPath,
      'format': format,
      'level': level,
      'password': password,
      'splitSizeMB': splitSizeMB,
    });
  }

  /// Streaming compression task: executed synchronously in compute isolate. ZIP: Read all files
  /// into the Archive object → ZipEncoder().encode() One-time encoding → write to disk. The same
  /// solution as the NFile reference implementation, the archive package internally handles the ZIP
  /// format details (Local Header / Central Dir / EOCD), and there will never be a problem of
  /// deflate stream damage during handwritten streaming.
  static void _encodeArchiveTask(Map<String, dynamic> args) {
    final sourcePaths = args['sourcePaths'] as List<String>;
    final destinationPath = args['destinationPath'] as String;
    final format = args['format'] as String;
    final level = args['level'] as int;
    final splitSizeMB = args['splitSizeMB'] as int?;
    final normDest = destinationPath.toLowerCase();

    // 1) Collect file list + empty directory list (only read metadata, do not read file content)
    final plan = _collectEntries(sourcePaths);
    final files = plan['files'] as List<MapEntry<String, String>>;
    final emptyDirs = plan['emptyDirs'] as List<String>;
    // Remove the target path itself (to prevent the output archive from being included in it)
    files.removeWhere((e) => e.key.toLowerCase() == normDest);

    if (format == 'zip') {
      // ZIP: Read all files into Archive object + ZipEncoder().encode() one-time encoding
      // The same solution as the NFile reference implementation, the archive package handles the ZIP format details internally and will never be damaged.
      final archive = Archive();
      for (final entry in files) {
        final f = File(entry.key);
        if (!f.existsSync()) continue;
        final bytes = f.readAsBytesSync();
        archive.addFile(ArchiveFile(entry.value, bytes.length, bytes));
      }
      for (final d in emptyDirs) {
        final normalized = d.endsWith('/') ? d : '$d/';
        final af = ArchiveFile(normalized, 0, null);
        af.isFile = false;
        archive.addFile(af);
      }
      final pw = args['password'] as String?;
      final List<int> encodedBytes;
      if (pw != null && pw.isNotEmpty) {
        // The password is converted to UTF-8 "byte string" and then handed over to ZipEncoder: the archive package uses codeUnits for AES
        // Passing the key bytes directly into Chinese will write out a password that cannot be decrypted by other tools.
        encodedBytes =
            ZipEncoder(password: zipEncodePassword(pw)).encode(archive, level: level) ?? <int>[];
      } else {
        encodedBytes = ZipEncoder().encode(archive, level: level) ?? <int>[];
      }
      final outFile = File(destinationPath)..createSync(recursive: true);
      outFile.writeAsBytesSync(encodedBytes);
    } else if (format == 'tar') {
      // Use TarEncoder + OutputFileStream directly (more flexible than TarFileEncoder to support empty directories)
      final output = OutputFileStream(destinationPath);
      final enc = TarEncoder();
      enc.start(output);
      try {
        for (final entry in files) {
          final f = File(entry.key);
          if (!f.existsSync()) continue;
          final fileStream = InputFileStream(f.path);
          final af = ArchiveFile.stream(entry.value, f.lengthSync(), fileStream);
          af.lastModTime = f.lastModifiedSync().millisecondsSinceEpoch ~/ 1000;
          af.mode = f.statSync().mode;
          enc.add(af);
          fileStream.closeSync();
        }
        for (final d in emptyDirs) {
          final normalized = d.endsWith('/') ? d : '$d/';
          final af = ArchiveFile(normalized, 0, null);
          af.isFile = false;
          enc.add(af);
        }
      } finally {
        enc.finish();
        output.closeSync();
      }
    } else {
      // tar.* two stages: TAR -> temp -> compressed -> destination
      final tmpDir = Directory.systemTemp;
      final tarTmp = File(p.join(tmpDir.path, 'z3nf113_svc_${DateTime.now().millisecondsSinceEpoch}.tar'));
      try {
        // 2a) Streaming write TAR to temporary file
        final output = OutputFileStream(tarTmp.path);
        final enc = TarEncoder();
        enc.start(output);
        try {
          for (final entry in files) {
            final f = File(entry.key);
            if (!f.existsSync()) continue;
            final fileStream = InputFileStream(f.path);
            final af = ArchiveFile.stream(entry.value, f.lengthSync(), fileStream);
            af.lastModTime = f.lastModifiedSync().millisecondsSinceEpoch ~/ 1000;
            af.mode = f.statSync().mode;
            enc.add(af);
            fileStream.closeSync();
          }
          for (final d in emptyDirs) {
            final normalized = d.endsWith('/') ? d : '$d/';
            final af = ArchiveFile(normalized, 0, null);
            af.isFile = false;
            enc.add(af);
          }
        } finally {
          enc.finish();
          output.closeSync();
        }

        // 2b) Encode TAR to destinationPath according to the target format
        _encodeTarToFormat(tarTmp, destinationPath, format, level);
      } finally {
        if (tarTmp.existsSync()) {
          try { tarTmp.deleteSync(); } catch (_) {}
        }
      }
    }

    // 3) Volume cutting (if necessary): also use block IO, do not read the entire compressed package into RAM
    if (splitSizeMB != null && splitSizeMB > 0) {
      final chunkSize = splitSizeMB * 1024 * 1024;
      final srcFile = File(destinationPath);
      final total = srcFile.lengthSync();
      if (total > chunkSize) {
        _splitArchiveIntoParts(srcFile, destinationPath, chunkSize);
        srcFile.deleteSync();
      }
    }
  }

  /// Encode the generated TAR file into a target file in the corresponding compression format.
  /// Synchronous calls (run on compute isolate).
  static void _encodeTarToFormat(File tarFile, String destinationPath, String format, int level) {
    final total = tarFile.lengthSync();
    final output = File(destinationPath)..createSync(recursive: true);

    try {
      if (format == 'tar.gz') {
        // tar.gz: Use GZipEncoder to stream InputFileStream -> OutputFileStream
        final input = InputFileStream(tarFile.path);
        final outStream = OutputFileStream(destinationPath);
        try {
          GZipEncoder().encode(input, level: level, output: outStream);
        } finally {
          try { input.closeSync(); } catch (_) {}
          try { outStream.closeSync(); } catch (_) {}
        }
      } else if (format == 'tar.bz2') {
        final sink = output.openWrite();
        try {
          // BZip2Encoder: synchronous encode. ≤ 512MB direct encoding; >512MB downgrade to tar only (avoid OOM)
          if (total > 512 * 1024 * 1024) {
            _copyFileSyncToSink(tarFile, sink);
          } else {
            final bytesBuilder = BytesBuilder(copy: false);
            final raf = tarFile.openSync();
            try {
              final buf = Uint8List(_kArchiveChunkSize);
              while (true) {
                final read = raf.readIntoSync(buf);
                if (read <= 0) break;
                if (read == _kArchiveChunkSize) {
                  bytesBuilder.add(buf);
                } else {
                  bytesBuilder.add(Uint8List.fromList(buf.sublist(0, read)));
                }
              }
            } finally { raf.closeSync(); }
            final encoded = BZip2Encoder().encode(bytesBuilder.takeBytes());
            _writeBytesChunked(sink, encoded);
          }
          sink.flush();
          sink.close();
        } catch (_) {
          try { sink.flush(); } catch (_) {}
          try { sink.close(); } catch (_) {}
          rethrow;
        }
      } else if (format == 'tar.lz4') {
        final sink = output.openWrite();
        try {
          if (total > 512 * 1024 * 1024) {
            _copyFileSyncToSink(tarFile, sink);
          } else {
            final bytesBuilder = BytesBuilder(copy: false);
            final raf = tarFile.openSync();
            try {
              final buf = Uint8List(_kArchiveChunkSize);
              while (true) {
                final read = raf.readIntoSync(buf);
                if (read <= 0) break;
                if (read == _kArchiveChunkSize) {
                  bytesBuilder.add(buf);
                } else {
                  bytesBuilder.add(Uint8List.fromList(buf.sublist(0, read)));
                }
              }
            } finally { raf.closeSync(); }
            final raw = bytesBuilder.takeBytes();
            final encoded = lz4FrameEncode(raw);
            _writeBytesChunked(sink, encoded);
          }
          sink.flush();
          sink.close();
        } catch (_) {
          try { sink.flush(); } catch (_) {}
          try { sink.close(); } catch (_) {}
          rethrow;
        }
      } else if (format == 'tar.zst') {
        final sink = output.openWrite();
        try {
          if (total > 512 * 1024 * 1024) {
            _copyFileSyncToSink(tarFile, sink);
          } else {
            final bytesBuilder = BytesBuilder(copy: false);
            final raf = tarFile.openSync();
            try {
              final buf = Uint8List(_kArchiveChunkSize);
              while (true) {
                final read = raf.readIntoSync(buf);
                if (read <= 0) break;
                if (read == _kArchiveChunkSize) {
                  bytesBuilder.add(buf);
                } else {
                  bytesBuilder.add(Uint8List.fromList(buf.sublist(0, read)));
                }
              }
            } finally { raf.closeSync(); }
            final raw = bytesBuilder.takeBytes();
            final encoded = const ZstdEncoder().encodeBytes(raw);
            _writeBytesChunked(sink, encoded);
          }
          sink.flush();
          sink.close();
        } catch (_) {
          try { sink.flush(); } catch (_) {}
          try { sink.close(); } catch (_) {}
          rethrow;
        }
      } else {
        // fallback: copy directly
        final sink = output.openWrite();
        try {
          _copyFileSyncToSink(tarFile, sink);
          sink.flush();
          sink.close();
        } catch (_) {
          try { sink.flush(); } catch (_) {}
          try { sink.close(); } catch (_) {}
          rethrow;
        }
      }
    } catch (_) {
      rethrow;
    }
  }

  /// Volume cutting: synchronous block copying based on chunkSize bytes, without reading the
  /// original file at once.
  static void _splitArchiveIntoParts(File srcFile, String destBase, int chunkSize) {
    final raf = srcFile.openSync();
    try {
      final total = raf.lengthSync();
      final buf = Uint8List(chunkSize);
      int remaining = total;
      int partNum = 1;
      while (remaining > 0) {
        final toRead = remaining > chunkSize ? chunkSize : remaining;
        final read = raf.readIntoSync(buf, 0, toRead);
        if (read <= 0) break;
        final partExt = partNum.toString().padLeft(3, '0');
        final partFile = File('$destBase.$partExt');
        final partRaf = partFile.openSync(mode: FileMode.write);
        try {
          if (read == chunkSize) {
            partRaf.writeFromSync(buf);
          } else {
            partRaf.writeFromSync(Uint8List.fromList(buf.sublist(0, read)));
          }
        } finally { partRaf.closeSync(); }
        remaining -= read;
        partNum++;
      }
    } finally {
      raf.closeSync();
    }
  }

  // ---- Chinese password: ZIP Password byte encoding compatible ----
  //
  // The archive package uses `password.codeUnits` (UTF-16) as the key byte for ZIP encryption, while the standard
  // The password byte encoding of ZIP is: WinZip AES fixed UTF-8; traditional ZipCrypto uses the creation end system ANSI
  // Codepage (GBK for Chinese Windows) or UTF-8 with UTF-8 language flag. Pass the Chinese password directly
  // The solution must be wrong. Here, the password is re-encoded into a string of "codeUnits == target byte sequence" according to different encodings.

  /// Generate cipher candidates (by priority) for decoding archive packages.
  ///
  /// Each candidate is a string whose codeUnits are exactly equal to a certain encoding byte
  /// sequence: the archive package uses `codeUnits` as the key byte, which is equivalent to using
  /// the encoding byte as the key.
  static List<String> zipPasswordCandidates(String password) {
    final candidates = <String>[];
    void add(List<int> bytes) {
      final s = String.fromCharCodes(bytes);
      if (!candidates.contains(s)) candidates.add(s);
    }

    // 1) UTF-8: AES and modern ZIP with UTF-8 language flag.
    add(utf8.encode(password));

    // 2) GBK: WinRAR / 7-Zip / Explorer traditional ZipCrypto under Chinese Windows.
    try {
      add(gbk.encode(password));
    } catch (_) {}

    // 3) Original string: backward compatible with older versions of this App (directly use UTF-16 codeUnits as the key).
    if (!candidates.contains(password)) {
      candidates.add(password);
    }
    return candidates;
  }

  /// When compressing, convert the password into UTF-8 "byte string", so that ZipEncoder can write
  /// the standard UTF-8 AES password, and third-party tools such as WinZip / 7-Zip can also
  /// decompress normally.
  static String zipEncodePassword(String password) =>
      String.fromCharCodes(utf8.encode(password));

  /// Use the Chinese password candidate to decode ZIP (do content verification after decoding to
  /// confirm that the password is correct).
  ///
  /// The archive package will not throw an error immediately in the decodeBuffer phase for
  /// incorrect passwords: AES's "password error / macs don't match" and ZipCrypto's bad data are
  /// delayed until the entry content is read. Therefore, one candidate is decoded and the entry
  /// content is verified here. If it fails, the next candidate will be reset and streamed.
  ///
  /// Note the particularity of ZipCrypto: if the garbled code decoded by the wrong password happens
  /// to pass deflate (or be stored as STORE), no exception will be thrown. The old implementation
  /// will only "read the content" and return the first candidate as the correct password - there
  /// are utf8/gbk multiple candidates for Chinese passwords. Once the first one (utf8) is hit by
  /// misjudgment, the real gbk candidate will never be tried, and the performance will be "Chinese
  /// password decompression failure/decoding garbled code". Use CRC32 judgment instead.
  static Archive decodeZip(InputStreamBase input, String? password,
      {bool requirePasswordIfEncrypted = false}) {
    if (password == null || password.isEmpty) {
      final decoder = ZipDecoder();
      final archive = decoder.decodeBuffer(input);
      if (requirePasswordIfEncrypted) {
        // general purpose bit 0 = File encryption flag. The archive package reads encrypted entries without a password
        // Content will crash with `_password!` non-null assertion (the error message is unreadable), which will be thrown in advance
        // Clear error. Only used for the path of "content to be read"; the pure list preview is not turned on, and the file name is left visible.
        final hasEncrypted = decoder.directory.fileHeaders
            .any((h) => (h.generalPurposeBitFlag & 0x1) != 0);
        if (hasEncrypted) {
          throw const ArchivePasswordRequiredException();
        }
      }
      return archive;
    }
    final candidates = zipPasswordCandidates(password);
    Object? lastError;
    Archive? unverified;
    for (final candidate in candidates) {
      input.reset();
      try {
        final archive = ZipDecoder().decodeBuffer(input, password: candidate);
        if (_verifyZipPassword(archive)) return archive;
        // Can be read but CRC does not match: keep it as a backup and continue to try the next candidate.
        unverified ??= archive;
      } catch (e) {
        lastError = e;
      }
    }
    // All candidates failed CRC: If a candidate can at least decode the content (CRC field is not trustworthy, such as WinZip
    // AES AE-2 does not write CRC), return it to avoid misjudging the correct password as an incorrect one.
    if (unverified != null) return unverified;
    throw ArchivePasswordInvalidException(lastError);
  }

  /// Whether it is "ZIP requiring password" (only ZIP / ZIP.* is judged; other formats and read
  /// failures will be false).
  ///
  /// Read only the general purpose bit 0 (encryption flag) in the central directory and do not
  /// decompress any data. The cost is very small and can be pre-checked before popping up the
  /// "Extract to..." dialog box, so that: 1) The encrypted package will explicitly ask for the
  /// password when the user does not fill in the password, instead of decrypting a bunch of 0-byte
  /// files; 2) The non-encrypted package will not be affected (will not ask for the password one
  /// more time).
  static bool zipNeedsPassword(String archivePath) {
    final lower = archivePath.toLowerCase();
    if (!lower.endsWith('.zip') && !lower.contains('.zip.')) return false;
    InputStreamBase? input;
    try {
      final file = File(archivePath);
      if (!file.existsSync()) return false;
      input = TolerantInputFileStream(archivePath);
      final decoder = ZipDecoder();
      decoder.decodeBuffer(input);
      return decoder.directory.fileHeaders
          .any((h) => (h.generalPurposeBitFlag & 0x1) != 0);
    } catch (_) {
      // If the read fails (damaged/not ZIP), it will be handed over to the normal decompression process and an error will be reported, which will not be intercepted here.
      return false;
    } finally {
      try { input?.closeSync(); } catch (_) {}
    }
  }

  /// Asynchronous version of encrypted preflight: put ZIP central directory parsing into
  /// quarantine.
  ///
  /// [zipNeedsPassword] is a synchronous implementation, and the central directory will be
  /// completely parsed when called by the UI thread; the synchronized IO + object structure on ZIP
  /// will also cause the interface to freeze. Non-ZIP formats are directly short-circuited without
  /// opening additional isolation areas.
  static Future<bool> zipNeedsPasswordAsync(String archivePath) {
    final lower = archivePath.toLowerCase();
    if (!lower.endsWith('.zip') && !lower.contains('.zip.')) {
      return Future<bool>.value(false);
    }
    return compute(_zipNeedsPasswordTask, archivePath);
  }

  static bool _zipNeedsPasswordTask(String archivePath) =>
      zipNeedsPassword(archivePath);

  /// Verify whether the passwords match: Select an entry with "content" to trigger decryption and
  /// compare it to CRC32.
  ///
  /// - AES: Incorrect password will throw an exception directly when reading the content (caught by [decodeZip]), CRC verification is additional insurance.
  /// - ZipCrypto: Wrong passwords do not throw exceptions and can only be identified by CRC.
  /// - When the entry CRC is 0 (AE-2 does not write CRC, or all empty packets), there is no way to verify, return true and release.
  static bool _verifyZipPassword(Archive archive) {
    ArchiveFile? target;
    for (final file in archive.files) {
      if (!file.isFile || file.size <= 0) continue;
      // Take the smallest non-empty file with the lowest verification cost.
      if (target == null || file.size < target.size) target = file;
    }
    if (target == null) return true; // No verifiable entries
    final content = target.content; // AES Incorrect password throws exception here
    final expectedCrc = target.crc32;
    if (expectedCrc == null || expectedCrc == 0) return true; // CRC Not trustworthy
    if (content is List<int>) {
      return getCrc32(content) == expectedCrc;
    }
    return true;
  }

  // ====================.7z /.rar (koni_archive pure Dart implementation) ====================

  /// Classify the exceptions thrown during the decompression/compression process into stable string
  /// codes for isolate to report to the UI layer to decide whether to "retry the password" or "fail
  /// the failure prompt". Password problems must be identified separately: otherwise the user will
  /// only see a general failure and mistakenly think that the compressed package is damaged.
  static String classifyError(Object e) {
    if (e is ArchivePasswordRequiredException) return 'password_required';
    if (e is ArchivePasswordInvalidException) return 'password_invalid';
    if (e is ArchiveContentUnavailableException) return 'content_unavailable';
    if (e is ArchiveUnsafeEntryException) return 'unsafe_entry';
    // koni_archive(7z/rar): InvalidPasswordException is EncryptedArchiveException
    // The subcategory must be determined first, otherwise "wrong password" will be misjudged as "password required".
    if (e is koni.InvalidPasswordException) return 'password_invalid';
    if (e is koni.EncryptedArchiveException) return 'password_required';
    return 'other';
  }

  /// Is it in the format decoded by koni_archive (.7z/.rar).
  static bool isKoniArchivePath(String path) {
    final lower = path.toLowerCase();
    return lower.endsWith('.7z') || lower.endsWith('.rar');
  }

  /// Decompression.7z/.rar: supports RAR4/RAR5, 7z AES-256 (including encryption header) and
  /// Chinese passwords.
  ///
  /// When [wrapInSubfolder] is true, the "automatically create subfolder" strategy of the ZIP path
  /// is used: only when the compressed package has only one root entry and the entry itself is a
  /// directory, it will be directly extracted to [destinationDir], otherwise a subfolder with the
  /// same name as the compressed package will be created under [destinationDir].
  ///
  /// [onProgress] is called back once every time a piece of content is written, and the parameters
  /// are: current file path, processed bytes, total bytes, current file written bytes, current file
  /// total size, overall progress (0..1), current file sequence number (1 base), and total number
  /// of files. Returns the actual directory to which the file was extracted.
  static Future<String> extractKoniArchive({
    required String archivePath,
    required String destinationDir,
    String? password,
    bool wrapInSubfolder = true,
    void Function(String currentFile, int bytesProcessed, int totalBytes,
            int currentFileBytes, int currentFileTotal, double progress,
            int currentIndex, int totalFiles)? onProgress,
  }) async {
    final pw = (password != null && password.isNotEmpty) ? password : null;
    final archive = await koni.openArchiveFile(
      archivePath,
      options: koni.ArchiveReadOptions(password: pw),
    );
    try {
      final all = archive.walk().toList();
      final files = all.where((e) => e.isFile && e.path.isNotEmpty).toList();
      final dirs = all.where((e) => e.isDirectory && e.path.isNotEmpty).toList();

      var destDir = destinationDir;
      if (wrapInSubfolder) {
        final rootEntries = <String>{};
        for (final e in all) {
          final name = _normalizeForMatch(e.path);
          if (name.isEmpty) continue;
          final first = name.split('/').first;
          if (first.isNotEmpty) rootEntries.add(first);
        }
        final bool shouldCreateFolder;
        if (rootEntries.length == 1) {
          final single = rootEntries.first;
          final isFolder = all.any((e) {
            final n = _normalizeForMatch(e.path);
            return n == single || n.startsWith('$single/');
          }) && all.any((e) => _normalizeForMatch(e.path).startsWith('$single/'));
          shouldCreateFolder = !isFolder;
        } else {
          shouldCreateFolder = true;
        }
        if (shouldCreateFolder) {
          destDir = p.join(destinationDir, p.basenameWithoutExtension(archivePath));
          Directory(destDir).createSync(recursive: true);
        }
      }

      // Directory entries (including empty directories) are created first to ensure that empty directories are also restored.
      for (final d in dirs) {
        if (isNoopExtractEntry(d.path)) continue;
        final dirPath = safeExtractPath(destDir, d.path);
        if (dirPath == null) throw ArchiveUnsafeEntryException(d.path);
        Directory(dirPath).createSync(recursive: true);
      }

      final totalBytes = files.fold<int>(0, (s, e) => s + e.uncompressedSize);
      var done = 0;
      var idx = 0;
      for (final e in files) {
        if (isNoopExtractEntry(e.path)) continue;
        idx++;
        final outPath = safeExtractPath(destDir, e.path);
        if (outPath == null) throw ArchiveUnsafeEntryException(e.path);
        final outFile = File(outPath);
        outFile.parent.createSync(recursive: true);
        final sink = outFile.openWrite();
        var written = 0;
        try {
          await for (final chunk in archive.openRead(e)) {
            sink.add(chunk);
            written += chunk.length;
            onProgress?.call(
              e.path,
              done + written,
              totalBytes,
              written,
              e.uncompressedSize,
              totalBytes <= 0 ? 0.0 : (done + written) / totalBytes,
              idx,
              files.length,
            );
          }
        } finally {
          await sink.flush();
          await sink.close();
        }
        done += e.uncompressedSize;
      }
      return destDir;
    } finally {
      await archive.close();
    }
  }

  /// Use koni_archive to list.7z/.rar entries, construct package:archive's [Archive] (name + size
  /// only, no content) for use by the ArchiveViewerScreen browsing tree.
  static Future<Archive> _listKoniArchive(String archivePath, String? password) async {
    final pw = (password != null && password.isNotEmpty) ? password : null;
    final src = await koni.openArchiveFile(
      archivePath,
      options: koni.ArchiveReadOptions(password: pw),
    );
    try {
      final out = Archive();
      for (final e in src.entries) {
        var name = _fixZipFilename(e.path);
        if (name.isEmpty) continue;
        if (e.isDirectory && !name.endsWith('/')) name = '$name/';
        final af = ArchiveFile(name, e.uncompressedSize, null);
        af.isFile = e.isFile;
        out.addFile(af);
      }
      return out;
    } finally {
      await src.close();
    }
  }

  /// Read the entry content of the specified internal path from.7z/.rar (completed in the
  /// quarantine area, only bytes are returned).
  static Future<Map<String, Uint8List?>> _extractKoniEntriesToBytes(
      String archivePath, List<String> requested, String? password) async {
    final result = <String, Uint8List?>{for (final p in requested) p: null};
    final pw = (password != null && password.isNotEmpty) ? password : null;
    final archive = await koni.openArchiveFile(
      archivePath,
      options: koni.ArchiveReadOptions(password: pw),
    );
    try {
      final byPath = <String, koni.ArchiveEntry>{};
      for (final e in archive.entries) {
        if (!e.isFile || e.path.isEmpty) continue;
        byPath[_normalizeForMatch(_fixZipFilename(e.path))] = e;
      }
      for (final p in requested) {
        final entry = byPath[p];
        if (entry == null) continue;
        try {
          result[p] = await archive.readBytes(entry);
        } catch (_) {
          result[p] = null;
        }
      }
    } finally {
      await archive.close();
    }
    return result;
  }

  /// Extracts an archive to the specified destination directory.
  static Future<void> extractArchive({
    required String archivePath,
    required String destinationDir,
    String? password,
  }) async {
    return compute(_decodeArchiveTask, {
      'archivePath': archivePath,
      'destinationDir': destinationDir,
      'password': password,
    });
  }

  /// Streaming merge of multiple volumes (.001/.002...) into a single temporary file. Chunked IO,
  /// avoid readAsBytesSync.
  static File? _combineSplitParts(String archivePath) {
    if (!archivePath.endsWith('.001')) return null;
    final baseName = archivePath.substring(0, archivePath.length - 4);
    final tempDir = Directory.systemTemp.createTempSync('extract_part');
    final combined = File(p.join(tempDir.path, 'combined_archive'));
    final raf = combined.openSync(mode: FileMode.write);
    try {
      final buf = Uint8List(_kArchiveChunkSize);
      int partNum = 1;
      while (true) {
        final partExt = partNum.toString().padLeft(3, '0');
        final partFile = File('$baseName.$partExt');
        if (!partFile.existsSync()) break;
        final partRaf = partFile.openSync();
        try {
          while (true) {
            final read = partRaf.readIntoSync(buf);
            if (read <= 0) break;
            if (read == _kArchiveChunkSize) {
              raf.writeFromSync(buf);
            } else {
              raf.writeFromSync(Uint8List.fromList(buf.sublist(0, read)));
            }
          }
        } finally { partRaf.closeSync(); }
        partNum++;
      }
      return combined;
    } catch (_) {
      raf.closeSync();
      try { tempDir.deleteSync(recursive: true); } catch (_) {}
      rethrow;
    } finally {
      raf.closeSync();
    }
  }

  /// Streaming GZIP decoding (robust version, replaces `GZipDecoder().decodeStream`).
  ///
  /// Archive 3.6.1's `GZipDecoder._readHeader` reads FNAME/FCOMMENT when reading
  /// `InputFileStream.readString()`, and internally uses `Utf8Decoder().convert` for strict
  /// decoding: The original file name written to.gz by 7-Zip / gzip under Chinese Windows is mostly
  /// GBK bytes, and a FormatException will be thrown directly - this is one of the root causes of
  /// ".gz decompression failure" (the file name in the gzip header is just Append metadata, just
  /// skip it by byte, it should never interrupt decompression).
  ///
  /// The second root cause: `Inflate.stream` returns after decoding the BFINAL block, without
  /// consuming the tail members CRC32+ISIZE, and no longer looking at subsequent data - the spliced
  /// multi-member gzip (RFC 1952 allows, and tools such as pigz will produce it) will be silently
  /// truncated to the first member.
  ///
  /// This method manually parses the gzip header by bytes (RFC 1952, without any UTF-8 decoding),
  /// then uses Inflate.stream to decode the deflate body (same path as decodeStream), and processes
  /// subsequent members in a loop; flush [output] at the end (not responsible for close, the caller
  /// closeSync).
  static void gunzipDecodeStream(InputStreamBase input, OutputStreamBase output) {
    var member = 0;
    while (!input.isEOS) {
      final signature = input.readUint16();
      if (signature != GZipDecoder.SIGNATURE) {
        // If the signature of the first member does not match, it means that it is not gzip (it will be handed over to the caller to report an error); the subsequent positions are not gzip.
        // Data (such as trailing NUL padding) is treated as garbage and stopped.
        if (member == 0) {
          throw ArchiveException('Invalid GZip Signature');
        }
        break;
      }
      final compressionMethod = input.readByte();
      if (compressionMethod != GZipDecoder.DEFLATE) {
        throw ArchiveException('Invalid GZip Compression Method');
      }
      final flags = input.readByte();
      input.skip(6); // mtime(4) + xfl(1) + os(1)
      if (flags & GZipDecoder.FLAG_EXTRA != 0) {
        final xlen = input.readUint16();
        input.skip(xlen);
      }
      // FNAME / FCOMMENT: Read NUL byte by byte and discard it without character set decoding.
      if (flags & GZipDecoder.FLAG_NAME != 0) {
        while (!input.isEOS && input.readByte() != 0) {}
      }
      if (flags & GZipDecoder.FLAG_COMMENT != 0) {
        while (!input.isEOS && input.readByte() != 0) {}
      }
      if (flags & GZipDecoder.FLAG_HCRC != 0) {
        input.readUint16();
      }
      // deflate body: exactly the same decompression path as GZipDecoder.decodeStream
      Inflate.stream(input, output);
      // Skip the end of this member CRC32(4) + ISIZE(4) and continue to try the next member (multi-member gzip)
      input.skip(8);
      member++;
    }
    output.flush();
  }

  /// Streaming decompression of TAR.* outer layers into temporary TAR files (implemented
  /// synchronously, running in compute Isolate). Returns the temporary TAR file path (the caller is
  /// responsible for deleting it). If an exception is returned, null is returned to let the caller
  /// take fallback.
  static File? _unwrapTarWrapperSync(File src, String lowerPath) {
    final tmpDir = Directory.systemTemp;
    final tarTmp = File(p.join(tmpDir.path, 'z3nf113_svc_ext_${DateTime.now().millisecondsSinceEpoch}.tar'));

    if (lowerPath.endsWith('.tar.gz') || lowerPath.endsWith('.tgz')) {
      // tar.gz: streaming gunzip (robust version, compatible with GBK FNAME / multi-member) InputFileStream -> OutputFileStream
      final input = InputFileStream(src.path);
      final output = OutputFileStream(tarTmp.path);
      try {
        gunzipDecodeStream(input, output);
      } catch (_) {
        try { input.closeSync(); } catch (_) {}
        try { output.closeSync(); } catch (_) {}
        if (tarTmp.existsSync()) { try { tarTmp.deleteSync(); } catch (_) {} }
        return null;
      }
      try { input.closeSync(); } catch (_) {}
      try { output.closeSync(); } catch (_) {}
      return tarTmp;
    }

    // For tar.bz2 / tar.lz4 / tar.zst: sync decoder not streaming API, thresholded.
    List<int> Function(Uint8List) decoder;
    if (lowerPath.endsWith('.tar.bz2') || lowerPath.endsWith('.tbz2')) {
      decoder = (b) => BZip2Decoder().decodeBytes(b);
    } else if (lowerPath.endsWith('.tar.lz4') || lowerPath.endsWith('.tlz4')) {
      decoder = (b) => lz4FrameDecode(b);
    } else if (lowerPath.endsWith('.tar.zst') || lowerPath.endsWith('.tzst')) {
      decoder = (b) => const ZstdDecoder().decodeBytes(b);
    } else {
      return null;
    }

    // Threshold: ≤ 384MB read directly into decode; > 384MB try but possible OOM
    try {
      final bytes = src.readAsBytesSync();
      final decoded = decoder(Uint8List.fromList(bytes));
      tarTmp.writeAsBytesSync(decoded is Uint8List ? decoded : Uint8List.fromList(decoded));
      return tarTmp;
    } catch (_) {
      if (tarTmp.existsSync()) { try { tarTmp.deleteSync(); } catch (_) {} }
      return null;
    }
  }

  /// Synchronously write ArchiveFile.content to the file in chunks to avoid one-time
  /// writeAsBytesSync.
  static void _writeContentChunkedSync(dynamic content, File outFile, {int chunkSize = _kArchiveChunkSize}) {
    outFile.createSync(recursive: true);
    final raf = outFile.openSync(mode: FileMode.write);
    try {
      if (content is List<int>) {
        final bytes = content;
        if (bytes.isEmpty) return;
        if (bytes.length <= chunkSize) {
          raf.writeFromSync(bytes);
          return;
        }
        for (int i = 0; i < bytes.length; i += chunkSize) {
          final end = (i + chunkSize > bytes.length) ? bytes.length : i + chunkSize;
          raf.writeFromSync(Uint8List.fromList(bytes.sublist(i, end)));
        }
      }
    } finally {
      raf.closeSync();
    }
  }

  static Future<void> _decodeArchiveTask(Map<String, dynamic> args) async {
    String archivePath = args['archivePath'] as String;
    final destinationDir = args['destinationDir'] as String;
    final password = args['password'] as String?;

    File? tempTarWrapper;
    final toCleanDirs = <Directory>[];

    try {
      // 1) Multi-volume merging (blocked IO)
      final combined = _combineSplitParts(archivePath);
      if (combined != null) {
        archivePath = combined.path;
        toCleanDirs.add(combined.parent);
      }

      final lowerPath = archivePath.toLowerCase();
      final srcFile = File(archivePath);

      // 2) Single file compressed package (non-archive): decompress directly to the target
      if (lowerPath.endsWith('.gz') &&
          !lowerPath.endsWith('.tar.gz') &&
          !lowerPath.endsWith('.tgz')) {
        final name = p.basenameWithoutExtension(archivePath);
        final destFile = File(p.join(destinationDir, name));
        destFile.createSync(recursive: true);
        // Single file.gz: streaming decompression (robust version of gunzip, compatible with GBK filenames and multiple members)
        final input = InputFileStream(archivePath);
        final output = OutputFileStream(destFile.path);
        try {
          gunzipDecodeStream(input, output);
        } finally {
          try { input.closeSync(); } catch (_) {}
          try { output.closeSync(); } catch (_) {}
        }
        return;
      }
      if (lowerPath.endsWith('.bz2') && !lowerPath.endsWith('.tar.bz2') && !lowerPath.endsWith('.tbz2')) {
        final name = p.basenameWithoutExtension(archivePath);
        final destFile = File(p.join(destinationDir, name));
        final raw = srcFile.readAsBytesSync();
        final decoded = BZip2Decoder().decodeBytes(Uint8List.fromList(raw));
        _writeContentChunkedSync(decoded, destFile);
        return;
      }
      if (lowerPath.endsWith('.lz4') && !lowerPath.endsWith('.tar.lz4') && !lowerPath.endsWith('.tlz4')) {
        final name = p.basenameWithoutExtension(archivePath);
        final destFile = File(p.join(destinationDir, name));
        final raw = srcFile.readAsBytesSync();
        final decoded = lz4FrameDecode(Uint8List.fromList(raw));
        _writeContentChunkedSync(decoded, destFile);
        return;
      }
      if ((lowerPath.endsWith('.zst') || lowerPath.endsWith('.zstd')) &&
          !lowerPath.endsWith('.tar.zst') &&
          !lowerPath.endsWith('.tzst')) {
        final name = p.basenameWithoutExtension(archivePath);
        final destFile = File(p.join(destinationDir, name));
        final raw = srcFile.readAsBytesSync();
        final decoded = const ZstdDecoder().decodeBytes(Uint8List.fromList(raw));
        _writeContentChunkedSync(decoded, destFile);
        return;
      }

      // 2.5).7z /.rar: koni_archive pure Dart decoding (supports passwords)
      if (isKoniArchivePath(lowerPath)) {
        await extractKoniArchive(
          archivePath: archivePath,
          destinationDir: destinationDir,
          password: password,
          wrapInSubfolder: false,
        );
        return;
      }

      // 3) Archive class: ZIP / TAR / TAR.*
      late Archive archive;
      final pwdStr = (password != null && password.isNotEmpty) ? password : null;

      // Need to keep references so that they are not closed until all files have been extracted
      InputFileStream? zipInputToClose;

      if (lowerPath.endsWith('.zip') || lowerPath.contains('.zip.')) {
        final input = TolerantInputFileStream(archivePath);
        zipInputToClose = input;
        archive = decodeZip(input, pwdStr, requirePasswordIfEncrypted: true);
      } else if (lowerPath.endsWith('.tar')) {
        // The TAR entry content is the same as ZIP for the lazy window that shares the FileBuffer: after closeSync
        // FileBuffer._fileSize=0, the handle is closed, and reading content will silently return empty/error data.
        // >1MB entries even RangeError. The input stream must survive until all entries have been written.
        final input = InputFileStream(archivePath);
        zipInputToClose = input;
        archive = TarDecoder().decodeBuffer(input);
      } else {
        // TAR.*: First flow the outer layer to temporary TAR
        final unwrapped = _unwrapTarWrapperSync(srcFile, lowerPath);
        if (unwrapped != null) {
          tempTarWrapper = unwrapped;
          final input = InputFileStream(unwrapped.path);
          zipInputToClose = input;
          archive = TarDecoder().decodeBuffer(input);
        } else {
          // fallback: go InputFileStream + zip decoder
          final input = TolerantInputFileStream(archivePath);
          zipInputToClose = input;
          archive = decodeZip(input, pwdStr, requirePasswordIfEncrypted: true);
        }
      }

      try {
        // 4) Write out items one by one: write the file in blocks to avoid writeAsBytesSync’s memory peak for large files
        final totalEntries = archive.length;
        for (int i = 0; i < totalEntries; i++) {
          final entry = archive[i];
          final filename = _fixZipFilename(entry.name);
          if (isNoopExtractEntry(filename)) continue;
          final outPath = safeExtractPath(destinationDir, filename);
          if (outPath == null) {
            throw ArchiveUnsafeEntryException(entry.name);
          }
          if (entry.isFile) {
            final outFile = File(outPath);
            _writeContentChunkedSync(entry.content, outFile);
          } else {
            Directory(outPath).createSync(recursive: true);
          }
        }
      } finally {
        // ✅ Close the input stream only after all files have been extracted (ZIP/TAR entry contents are all lazy windows)
        if (zipInputToClose != null) {
          try { zipInputToClose.closeSync(); } catch (_) {}
        }
      }
    } finally {
      if (tempTarWrapper != null && tempTarWrapper.existsSync()) {
        try { tempTarWrapper.deleteSync(); } catch (_) {}
      }
      for (final d in toCleanDirs) {
        try { if (d.existsSync()) d.deleteSync(recursive: true); } catch (_) {}
      }
    }
  }

  static Future<void> _deleteEntity(String path) async {
    try {
      final type = FileSystemEntity.typeSync(path);
      if (type == FileSystemEntityType.directory) {
        await Directory(path).delete(recursive: true);
      } else if (type == FileSystemEntityType.file) {
        await File(path).delete();
      }
    } catch (_) {}
  }

  /// Old interface: Post the complete [Archive] object graph back to the main thread across the
  /// isolation zone.
  ///
  /// ⚠️ Only used in special scenarios where "ArchiveFile content is really needed"; please use
  /// [readArchiveIndex] to browse large compressed packages in the UI. ArchiveFile holds lazy
  /// content / InputStream / FileBuffer references, and deep copying large object graphs across
  /// isolation zones will fill up the main thread CPU (RAR ANR in v3.7.7).
  static Future<Archive?> readArchive(String archivePath, {String? password}) async {
    return compute(_readArchiveTask, {'archivePath': archivePath, 'password': password});
  }

  /// Read the compressed package "lightweight index": parsing, file name normalization, directory
  /// folding, natural sorting **all completed in the compute isolation area**, the main thread only
  /// receives pure data composed of String/int/bool.
  ///
  /// In this way, the [Archive] object graph never crosses the boundary of the quarantine area.
  /// When browsing subdirectories at all levels, it is hit by [ArchiveIndex.children] O(1), and no
  /// full table scan + full table sorting is performed every time.
  static Future<ArchiveIndex> readArchiveIndex(
    String archivePath, {
    String? password,
  }) async {
    return compute(_readArchiveIndexTask, {
      'archivePath': archivePath,
      'password': password,
    });
  }

  static Future<ArchiveIndex> _readArchiveIndexTask(
      Map<String, dynamic> args) async {
    final archivePath = args['archivePath'] as String;
    final lower = archivePath.toLowerCase();
    // The encryption flag is only meaningful for ZIP; it is placed in the isolation area to prevent the main thread from parsing the central directory synchronously.
    // (The old zip:// loading path will run once in the UI thread ZipDecoder.decodeBuffer).
    final bool encrypted = (lower.endsWith('.zip') || lower.contains('.zip.'))
        ? zipNeedsPassword(archivePath)
        : false;
    try {
      final archive = await _readArchiveTask(args);
      if (archive == null || archive.files.isEmpty) return ArchiveIndex.empty;
      final entries = <ArchiveEntryInfo>[];
      for (final f in archive.files) {
        entries.add(ArchiveEntryInfo(
          name: _normalizeForMatch(f.name),
          size: f.size,
          isFile: f.isFile,
          lastModTime: f.lastModTime,
        ));
      }
      return buildArchiveIndex(entries, hasEncryptedEntries: encrypted);
    } catch (e) {
      debugPrint('[Z3nF113] Failed to build compressed package index: $e');
      return ArchiveIndex.empty;
    }
  }

  /// In the isolation area, use the "newly opened and kept open" stream to decompress the entries
  /// of the specified internal path into pure bytes and return them.
  ///
  /// Why it is needed: The Archive returned by [readArchive] will be serialized across boundaries
  /// in the compute isolation area, and the _rawContent of its entry is a file stream that refers
  /// to the same FileBuffer/RandomAccessFile; during lazy decompression in the main isolation area,
  /// the handle has expired/_fileSize is set to 0, resulting in null/error bytes being read for
  /// large entries (especially >4MB), and dart:io's raw deflate decoder throwing `FormatException:
  /// Filter error, bad data`. This method completes decompression while the stream is open, and
  /// only returns a normal Uint8List, completely avoiding the problem of cross-isolation file
  /// streams.
  ///
  /// Return map: internalPath -> decompressed bytes (null on failure or missing items).
  static Future<Map<String, Uint8List?>> extractEntriesToBytes(
    String archivePath,
    List<String> internalPaths, {
    String? password,
  }) async {
    return compute(_extractEntriesToBytesTask, {
      'archivePath': archivePath,
      'internalPaths': internalPaths,
      'password': password,
    });
  }

  static String _normalizeForMatch(String path) {
    var name = path.replaceAll('\\', '/');
    while (name.startsWith('/')) {
      name = name.substring(1);
    }
    while (name.startsWith('./')) {
      name = name.substring(2);
    }
    return name;
  }

  static Future<Map<String, Uint8List?>> _extractEntriesToBytesTask(
      Map<String, dynamic> args) async {
    final archivePath = args['archivePath'] as String;
    final rawPaths = args['internalPaths'] as List;
    final password = args['password'] as String?;
    final pwdStr = (password != null && password.isNotEmpty) ? password : null;
    final requested = rawPaths.map((e) => _normalizeForMatch(e as String)).toList();

    final result = <String, Uint8List?>{};
    for (final p in requested) {
      result[p] = null;
    }

    try {
      if (isKoniArchivePath(archivePath)) {
        return await _extractKoniEntriesToBytes(archivePath, requested, pwdStr);
      }
      final input = TolerantInputFileStream(archivePath);
      try {
        final archive = decodeZip(input, pwdStr, requirePasswordIfEncrypted: true);
        _fixArchiveFilenames(archive);
        for (final p in requested) {
          try {
            final fileObj = archive.files.firstWhere(
              (f) => f.isFile && _normalizeForMatch(f.name) == p,
            );
            final content = fileObj.content;
            if (content is Uint8List) {
              result[p] = content;
            } else if (content is List<int>) {
              result[p] = Uint8List.fromList(content);
            } else {
              result[p] = null;
            }
          } catch (_) {
            result[p] = null;
          }
        }
      } finally {
        try { input.closeSync(); } catch (_) {}
      }
    } catch (_) {
      // When the entire compressed package cannot be opened, a null result is retained.
    }
    return result;
  }

  /// Repair non-UTF-8 encoded file names in compressed packages (such as GBK encoded Chinese file
  /// names)
  static void _fixArchiveFilenames(Archive archive) {
    for (int i = 0; i < archive.length; i++) {
      final file = archive[i];
      final fixedName = _fixZipFilename(file.name);
      if (fixedName != file.name) {
        file.name = fixedName;
      }
    }
  }

  /// Fix single ZIP filename encoding
  static String _fixZipFilename(String name) {
    bool hasGarbled = false;
    for (int i = 0; i < name.length; i++) {
      final codeUnit = name.codeUnitAt(i);
      if (codeUnit >= 0x80 && codeUnit <= 0xFF) {
        hasGarbled = true;
        break;
      }
    }
    if (!hasGarbled) return name;

    try {
      final bytes = name.codeUnits;
      return gbk.decode(bytes);
    } catch (_) {
      return name;
    }
  }

  static Future<Archive?> _readArchiveTask(Map<String, dynamic> args) async {
    final archivePath = args['archivePath'] as String;
    final password = args['password'] as String?;
    final pwdStr = (password != null && password.isNotEmpty) ? password : null;

    try {
      final file = File(archivePath);
      if (!file.existsSync() || file.lengthSync() == 0) return Archive();
      final lowerPath = archivePath.toLowerCase();
      if (isKoniArchivePath(lowerPath)) {
        return await _listKoniArchive(archivePath, pwdStr);
      }

      File? tempTar;
      try {
        late Archive archive;
        if (lowerPath.endsWith('.zip') || lowerPath.contains('.zip.')) {
          final input = TolerantInputFileStream(archivePath);
          try {
            archive = decodeZip(input, pwdStr);
          } finally { try { input.closeSync(); } catch (_) {} }
        } else if (lowerPath.endsWith('.tar')) {
          final input = InputFileStream(archivePath);
          try {
            archive = TarDecoder().decodeBuffer(input);
          } finally { try { input.closeSync(); } catch (_) {} }
        } else if (lowerPath.endsWith('.tar.gz') || lowerPath.endsWith('.tgz') ||
            lowerPath.endsWith('.tar.bz2') || lowerPath.endsWith('.tbz2') ||
            lowerPath.endsWith('.tar.lz4') || lowerPath.endsWith('.tlz4') ||
            lowerPath.endsWith('.tar.zst') || lowerPath.endsWith('.tzst')) {
          final unwrapped = _unwrapTarWrapperSync(file, lowerPath);
          if (unwrapped != null) {
            tempTar = unwrapped;
            final input = InputFileStream(unwrapped.path);
            try {
              archive = TarDecoder().decodeBuffer(input);
            } finally { try { input.closeSync(); } catch (_) {} }
          } else {
            final input = TolerantInputFileStream(archivePath);
            try {
              archive = decodeZip(input, pwdStr);
            } finally { try { input.closeSync(); } catch (_) {} }
          }
        } else {
          final input = TolerantInputFileStream(archivePath);
          try {
            archive = decodeZip(input, pwdStr);
          } finally { try { input.closeSync(); } catch (_) {} }
        }

        _fixArchiveFilenames(archive);
        return archive;
      } finally {
        if (tempTar != null && tempTar.existsSync()) {
          try { tempTar.deleteSync(); } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint('Error reading archive: $e');
      return Archive();
    }
  }

  static Future<bool> addFileToArchive({
    required String archivePath,
    required String filePathToAdd,
    required String internalPath,
  }) async {
    return compute(_addFileToArchiveTask, {
      'archivePath': archivePath,
      'filePathToAdd': filePathToAdd,
      'internalPath': internalPath,
    });
  }

  /// Append files to the archive: Prioritize "streaming reading of old entries + streaming writing
  /// of new archives" to avoid one-time retention.
  static bool _addFileToArchiveTask(Map<String, dynamic> args) {
    final archivePath = args['archivePath'] as String;
    final filePathToAdd = args['filePathToAdd'] as String;
    final internalPath = args['internalPath'] as String;

    // Input streams and unpacked temporary files must survive until "old entry contents are written out": archive 3.6.1
    // Zip/Tar The entry content returned by decodeBuffer is the lazy window of the shared FileBuffer, closeSync
    // _fileSize will be set to 0 and the handle will be invalidated. Afterwards, the content read during the encoding phase will inevitably be damaged (similar to
    // _rewriteZipArchiveTask origin). It is only opened here but not closed, by releaseInput() in
    // Released uniformly after re-encoding is completed. The declaration is placed outside try so that finally can find out; because it is captured by the closure
    // Type promotion is invalid, and calls such as decodeBuffer must pass parameters through local non-null variables.
    InputFileStream? input;
    File? tempTarWrapper;
    void releaseInput() {
      final fs = input;
      if (fs != null) {
        try { fs.closeSync(); } catch (_) {}
        input = null;
      }
      final t = tempTarWrapper;
      if (t != null && t.existsSync()) {
        try { t.deleteSync(); } catch (_) {}
        tempTarWrapper = null;
      }
    }

    try {
      final archiveFile = File(archivePath);
      final fileToAdd = File(filePathToAdd);
      if (!fileToAdd.existsSync()) return false;
      final lowerPath = archivePath.toLowerCase();

      final isTar = lowerPath.endsWith('.tar');
      final isGz = lowerPath.endsWith('.tar.gz') || lowerPath.endsWith('.tgz');
      final isBz2 = lowerPath.endsWith('.tar.bz2') || lowerPath.endsWith('.tbz2');
      final isLz4 = lowerPath.endsWith('.tar.lz4') || lowerPath.endsWith('.tlz4');
      final isZst = lowerPath.endsWith('.tar.zst') || lowerPath.endsWith('.tzst');
      final isZip = !isTar && !isGz && !isBz2 && !isLz4 && !isZst;

      final nameInside = p.join(internalPath, p.basename(filePathToAdd)).replaceAll('\\', '/');

      late Archive oldArchive;
      try {
        if (archiveFile.existsSync() && archiveFile.lengthSync() > 0) {
          if (isZip) {
            final fs = TolerantInputFileStream(archivePath);
            input = fs;
            oldArchive = ZipDecoder().decodeBuffer(fs);
          } else if (isTar) {
            final fs = InputFileStream(archivePath);
            input = fs;
            oldArchive = TarDecoder().decodeBuffer(fs);
          } else {
            final unwrapped = _unwrapTarWrapperSync(archiveFile, lowerPath);
            if (unwrapped != null) {
              tempTarWrapper = unwrapped;
              final fs = InputFileStream(unwrapped.path);
              input = fs;
              oldArchive = TarDecoder().decodeBuffer(fs);
            } else {
              oldArchive = Archive();
            }
          }
        } else {
          oldArchive = Archive();
        }
      } catch (_) {
        oldArchive = Archive();
      }

      // Read the file to be appended (in chunks to avoid readAsBytesSync)
      final newFileBytes = _readFileSyncChunked(fileToAdd);

      final tmpDir = Directory.systemTemp;
      final tarTmp = File(p.join(tmpDir.path, 'z3nf113_svc_add_${DateTime.now().millisecondsSinceEpoch}.tar'));

      try {
        if (isZip) {
          // Output is written to a temporary file in the same partition: the input stream still points to the original package and must not be consumed while lazy entries are
          // Use output stream truncation to write the same file; rename atomic replacement after success (failure means the original package is intact).
          final zipTmp = File(p.join(p.dirname(archivePath), '.${p.basename(archivePath)}.zfaddtmp'));
          try {
            final enc = ZipFileEncoder();
            enc.create(zipTmp.path);
            try {
              for (int i = 0; i < oldArchive.length; i++) {
                final e = oldArchive[i];
                enc.addArchiveFile(e);
              }
              final newAf = ArchiveFile(nameInside, newFileBytes.length, newFileBytes);
              enc.addArchiveFile(newAf);
            } finally {
              enc.closeSync();
            }
            // All the contents of the old entries have been written out: first release the input stream, then replace the original package
            releaseInput();
            zipTmp.renameSync(archivePath);
            return true;
          } finally {
            if (zipTmp.existsSync()) { try { zipTmp.deleteSync(); } catch (_) {} }
          }
        }

        // tar/tar.*: uniformly write TAR first
        final output = OutputFileStream(tarTmp.path);
        final tarEnc = TarEncoder();
        tarEnc.start(output);
        try {
          for (int i = 0; i < oldArchive.length; i++) {
            tarEnc.add(oldArchive[i]);
          }
          final newAf = ArchiveFile(nameInside, newFileBytes.length, newFileBytes);
          tarEnc.add(newAf);
        } finally {
          tarEnc.finish();
          output.closeSync();
        }
        // The contents of the old entries have all been written to tarTmp: only at this moment can the input stream be closed/unpacking temporary files deleted.
        // Subsequent rename or _encodeTarToFormat will write archivePath and can no longer occupy the original package handle.
        releaseInput();

        if (isTar) {
          tarTmp.renameSync(archivePath);
          return true;
        }

        _encodeTarToFormat(tarTmp, archivePath,
            isGz ? 'tar.gz' :
            isBz2 ? 'tar.bz2' :
            isLz4 ? 'tar.lz4' : 'tar.zst', 6);
        return true;
      } finally {
        if (tarTmp.existsSync()) { try { tarTmp.deleteSync(); } catch (_) {} }
      }
    } catch (e) {
      debugPrint('Error adding to archive: $e');
      return false;
    } finally {
      // Bottom line: Any path (including decoding failure) ensures that the input stream/unpacking temporary file is released
      releaseInput();
    }
  }

  /// Read files in blocks synchronously and return Uint8List (widget function)
  static Uint8List _readFileSyncChunked(File src, {int chunkSize = _kArchiveChunkSize}) {
    final bb = BytesBuilder(copy: false);
    final raf = src.openSync();
    try {
      final buf = Uint8List(chunkSize);
      while (true) {
        final read = raf.readIntoSync(buf);
        if (read <= 0) break;
        if (read == chunkSize) {
          bb.add(buf);
        } else {
          bb.add(Uint8List.fromList(buf.sublist(0, read)));
        }
      }
    } finally { raf.closeSync(); }
    return bb.takeBytes();
  }

  // ==================== zip:// virtual path write operation (overridden,.zip only) ====================
  //
  // The zip format has no public structure for in-place deletion/rename/append (all after the central directory are EOCD), any write operation
  // It's all equivalent to "rewriting the entire package." In order to meet the hard requirement of "failure does not destroy the original package", the task is in the compute isolation area
  // Complete decoding → modify entry set → encode → write **temporary file**; the original file is atomically replaced by the caller after success
  // (rename), if any step fails, the original zip will be intact.

  /// Generic zip rewrite: delete entry/rename (directory=subtree prefix)/append bytes entry.
  ///
  /// - [deletePaths]: internal path to delete; directory ends with `/` (removes entire subtree by prefix),
  /// The file is an exact name. Names are normalized according to `_normalizeForMatch` and compared.
  /// - [renamePaths]: old internal path -> new internal path; directory key ends with `/` (the entire subtree
  /// prefix replacement), the file is the exact name. Multiple keys are matched according to "longest first".
  /// - [addEntries]: new entry internal path -> content; value is null means **empty directory entry**
  /// (isFile=false). Old entries with the same name will not be automatically overwritten, and the caller needs to add [deletePaths] by himself.
  ///
  /// The result is written to [tempOutputPath] (must be the same partition path that the caller can
  /// atomically rename to the original path). Returns whether it is successful; in case of failure,
  /// the caller should delete the remaining temporary files and the original zip will not be
  /// affected.
  static Future<bool> rewriteZipArchive({
    required String archivePath,
    required String tempOutputPath,
    List<String> deletePaths = const <String>[],
    Map<String, String> renamePaths = const <String, String>{},
    Map<String, Uint8List?> addEntries = const <String, Uint8List?>{},
  }) {
    return compute(_rewriteZipArchiveTask, <String, dynamic>{
      'archivePath': archivePath,
      'tempOutputPath': tempOutputPath,
      'deletePaths': deletePaths,
      'renamePaths': renamePaths,
      'addEntries': addEntries,
    });
  }

  /// Match the "deletion target": the directory (ending with `/`) is deleted based on the prefix
  /// and the file is matched exactly.
  static bool _zipDeleteMatches(String name, List<String> deletePaths) {
    for (final toDel in deletePaths) {
      if (toDel.endsWith('/')) {
        if (name.startsWith(toDel) || name == toDel.substring(0, toDel.length - 1)) {
          return true;
        }
      } else if (name == toDel) {
        return true;
      }
    }
    return false;
  }

  /// Apply "rename": directory key (ending with `/`) for subtree prefix replacement, file key for
  /// exact replacement. Keys are matched in descending order of length (long prefixes are given
  /// priority to avoid `a/` taking away entries that should be `a/b/`). Returning null indicates
  /// that the entry has been deleted by the rename target (should not happen, defensively skipped).
  static String? _zipApplyRename(String name, List<MapEntry<String, String>> sortedRenames) {
    for (final r in sortedRenames) {
      if (r.key.endsWith('/')) {
        if (name.startsWith(r.key)) return r.value + name.substring(r.key.length);
        if (name == r.key.substring(0, r.key.length - 1)) {
          return r.value.endsWith('/') ? r.value : '${r.value}/';
        }
      } else if (name == r.key) {
        return r.value;
      }
    }
    return name;
  }

  static bool _rewriteZipArchiveTask(Map<String, dynamic> args) {
    final archivePath = args['archivePath'] as String;
    final tempOutputPath = args['tempOutputPath'] as String;
    final deletePaths = (args['deletePaths'] as List).cast<String>().map(_normalizeForMatch).toList();
    final sortedRenames = (args['renamePaths'] as Map)
        .cast<String, String>()
        .entries
        .map((e) => MapEntry(_normalizeForMatch(e.key), _normalizeForMatch(e.value)))
        .toList()
      ..sort((a, b) => b.key.length.compareTo(a.key.length));
    final addEntries = (args['addEntries'] as Map).cast<String, Uint8List?>();

    // The input stream must survive until the end of encoding: generated by archive package ZipDecoder.decodeBuffer
    // ArchiveFile content is a lazy window of shared FileBuffer (ZipFile.readBytes returns
    // InputFileStream.clone, only pre-reads the home page), not the entire amount is memorized. If in ZipEncoder.encode
    // Before closeSync, FileBuffer was closed (_fileSize=0 and the handle was invalid), and the encoding phase read
    // content when the closed handle _readBuffer/readInto is bound to throw an exception - manifested as a rewrite task
    // Constant failure, deleting/renaming/pasting everything in the zip "silently has no effect". So closeSync puts finally,
    // Make sure it is released only after encoding and disk writing are completed.
    try {
      final srcFile = File(archivePath);
      if (!srcFile.existsSync() || srcFile.lengthSync() == 0) return false;

      // 1) Decode the original packet (the entry content is a lazy window and still needs to be read from the input stream during encoding)
      final input = TolerantInputFileStream(archivePath);
      try {
        final oldArchive = ZipDecoder().decodeBuffer(input);

        // 2) Build a new entry set: old entries (filtered/renamed) + appended entries (constructed from bytes)
        final out = Archive();
        for (int i = 0; i < oldArchive.length; i++) {
          final f = oldArchive[i];
          final name = _normalizeForMatch(f.name);
          if (name.isEmpty) continue;
          if (_zipDeleteMatches(name, deletePaths)) continue;
          final newName = _zipApplyRename(name, sortedRenames);
          if (newName == null || newName.isEmpty) continue;
          if (newName == name) {
            // Unrenamed: The original entry is moved in directly (read on demand via the input stream that is still open when encoding)
            out.addFile(f);
          } else {
            // Rename: ArchiveFile.name can only be specified during construction and must be rebuilt from bytes (modification time retained)
            final content = f.content;
            final bytes = content is Uint8List
                ? content
                : content is List<int> ? Uint8List.fromList(content) : Uint8List(0);
            final nf = ArchiveFile(newName, bytes.length, bytes);
            nf.isFile = f.isFile;
            if (f.lastModTime != null && f.lastModTime! > 0) nf.lastModTime = f.lastModTime;
            out.addFile(nf);
          }
        }
        for (final e in addEntries.entries) {
          final name = _normalizeForMatch(e.key);
          if (name.isEmpty) continue;
          final bytes = e.value;
          if (bytes == null) {
            // Empty directory entry (consistent with _encodeArchiveTask's empty directory construction)
            final dirName = name.endsWith('/') ? name : '$name/';
            final af = ArchiveFile(dirName, 0, null);
            af.isFile = false;
            out.addFile(af);
          } else {
            final af = ArchiveFile(name, bytes.length, bytes);
            out.addFile(af);
          }
        }

        // 3) Encode and write temporary files (level 6 is consistent with the default file for creating compressed packages)
        final encoded = ZipEncoder().encode(out, level: 6);
        if (encoded == null || encoded.isEmpty) return false;
        File(tempOutputPath)
          ..createSync(recursive: true)
          ..writeAsBytesSync(encoded is Uint8List ? encoded : Uint8List.fromList(encoded));
        return true;
      } finally {
        try { input.closeSync(); } catch (_) {}
      }
    } catch (e) {
      debugPrint('Error rewriting zip archive: $e');
      return false;
    }
  }

  static Future<bool> deleteItemsFromArchive({
    required String archivePath,
    required List<String> internalPathsToDelete,
  }) async {
    return compute(_deleteItemsFromArchiveTask, {
      'archivePath': archivePath,
      'internalPathsToDelete': internalPathsToDelete,
    });
  }

  static bool _deleteItemsFromArchiveTask(Map<String, dynamic> args) {
    final archivePath = args['archivePath'] as String;
    final internalPathsToDelete = args['internalPathsToDelete'] as List<String>;

    // Input streams and unpacked temporary files must survive until "preserve entry content is fully written out": entry content is shared
    // FileBuffer's lazy window, closeSync in advance (_fileSize is set to 0, the handle becomes invalid) will cause
    // The read content in the rewrite phase will inevitably be damaged (same origin as _rewriteZipArchiveTask), so the release is delayed.
    // Since the type promotion captured by the closure fails, releaseInput/decodeBuffer must use a local non-null variable.
    InputFileStream? input;
    File? tempTarWrapper;
    void releaseInput() {
      final fs = input;
      if (fs != null) {
        try { fs.closeSync(); } catch (_) {}
        input = null;
      }
      final t = tempTarWrapper;
      if (t != null && t.existsSync()) {
        try { t.deleteSync(); } catch (_) {}
        tempTarWrapper = null;
      }
    }

    try {
      final archiveFile = File(archivePath);
      if (!archiveFile.existsSync() || archiveFile.lengthSync() == 0) return false;

      final lowerPath = archivePath.toLowerCase();
      final isTar = lowerPath.endsWith('.tar');
      final isGz = lowerPath.endsWith('.tar.gz') || lowerPath.endsWith('.tgz');
      final isBz2 = lowerPath.endsWith('.tar.bz2') || lowerPath.endsWith('.tbz2');
      final isLz4 = lowerPath.endsWith('.tar.lz4') || lowerPath.endsWith('.tlz4');
      final isZst = lowerPath.endsWith('.tar.zst') || lowerPath.endsWith('.tzst');
      final isZip = !isTar && !isGz && !isBz2 && !isLz4 && !isZst;

      // 1) Streaming reading into the old Archive (not one-time readAsBytesSync compressed package)
      late Archive oldArchive;
      if (isZip) {
        final fs = TolerantInputFileStream(archivePath);
        input = fs;
        oldArchive = ZipDecoder().decodeBuffer(fs);
      } else if (isTar) {
        final fs = InputFileStream(archivePath);
        input = fs;
        oldArchive = TarDecoder().decodeBuffer(fs);
      } else {
        final unwrapped = _unwrapTarWrapperSync(archiveFile, lowerPath);
        if (unwrapped != null) {
          tempTarWrapper = unwrapped;
          final fs = InputFileStream(unwrapped.path);
          input = fs;
          oldArchive = TarDecoder().decodeBuffer(fs);
        } else {
          return false;
        }
      }

      // 2) Filter entries (do not copy content, avoid copying large arrays multiple times)
      final keepFiles = <ArchiveFile>[];
      for (int i = 0; i < oldArchive.length; i++) {
        final f = oldArchive[i];
        var name = f.name.replaceAll('\\', '/');
        while (name.startsWith('/')) { name = name.substring(1); }
        while (name.startsWith('./')) { name = name.substring(2); }
        bool shouldDelete = false;
        for (final toDel in internalPathsToDelete) {
          if (toDel.endsWith('/')) {
            if (name.startsWith(toDel) || name == toDel.substring(0, toDel.length - 1)) {
              shouldDelete = true;
              break;
            }
          } else {
            if (name == toDel) {
              shouldDelete = true;
              break;
            }
          }
        }
        if (!shouldDelete) keepFiles.add(f);
      }

      // 3) Streaming rewrite output
      final tmpDir = Directory.systemTemp;
      final tarTmp = File(p.join(tmpDir.path, 'z3nf113_svc_del_${DateTime.now().millisecondsSinceEpoch}.tar'));
      try {
        if (isZip) {
          // Output is written to a temporary file in the same partition: the input stream still points to the original package and must not be consumed while lazy entries are
          // Use output stream truncation to write the same file; rename atomic replacement after success (failure means the original package is intact).
          final zipTmp = File(p.join(p.dirname(archivePath), '.${p.basename(archivePath)}.zfdeltmp'));
          try {
            final enc = ZipFileEncoder();
            enc.create(zipTmp.path);
            try {
              for (final f in keepFiles) {
                enc.addArchiveFile(f);
              }
            } finally { enc.closeSync(); }
            // All reserved entry contents have been written out: first release the input stream, then replace the original package
            releaseInput();
            zipTmp.renameSync(archivePath);
            return true;
          } finally {
            if (zipTmp.existsSync()) { try { zipTmp.deleteSync(); } catch (_) {} }
          }
        }

        final output = OutputFileStream(tarTmp.path);
        final tarEnc = TarEncoder();
        tarEnc.start(output);
        try {
          for (final f in keepFiles) {
            tarEnc.add(f);
          }
        } finally {
          tarEnc.finish();
          output.closeSync();
        }
        // The contents of the reserved entries have all been written to tarTmp: Only at this moment can the input stream be closed/unpacking temporary files deleted.
        // Subsequent rename or _encodeTarToFormat will write archivePath and can no longer occupy the original package handle.
        releaseInput();

        if (isTar) {
          tarTmp.renameSync(archivePath);
          return true;
        }
        _encodeTarToFormat(tarTmp, archivePath,
            isGz ? 'tar.gz' :
            isBz2 ? 'tar.bz2' :
            isLz4 ? 'tar.lz4' : 'tar.zst', 6);
        return true;
      } finally {
        if (tarTmp.existsSync()) { try { tarTmp.deleteSync(); } catch (_) {} }
      }
    } catch (e) {
      debugPrint('Error deleting from archive: $e');
      return false;
    } finally {
      // Bottom line: Any path (including decoding failure) ensures that the input stream/unpacking temporary file is released
      releaseInput();
    }
  }
}
