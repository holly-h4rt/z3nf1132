import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';

/// APK ZIP Rewriter (pure Dart).
///
/// Rearrange the output after parsing all entries from the original APK:
/// - `resources.arsc` → **STORED + 4 byte alignment** (Android 11+ for targetSdk≥30
/// The APK has a hard requirement that arsc is uncompressed and aligned, and the ZipEncoder of the archive library cannot control it.
/// Aligned, so the output terminal writes itself);
/// - `AndroidManifest.xml` → Recompress after rewriting according to the caller;
/// - **Remaining entries →Mux the compressed stream of the source packet as is** (no recompression). This way the clone volume is the same as the source package
/// Basically the same - what compression level is used for the source package/whether it is STORED, the cloned package will remain the same to avoid
/// "Changing the level of compression leads to volume drift" (this application has appeared 74→45MB, soda music 122→131MB)
/// Two-way drift); at the same time, decompression + recompression of all entries is omitted, and the cloning speed is greatly improved;
/// - The old signature product under `META-INF/` → discarded (re-signed by the subsequent APK Signature Scheme v2).
///
/// Note: The native lib of STORED in the source package no longer guarantees page alignment after
/// reuse, so the engine side must simultaneously force `extractNativeLibs` of the manifest to true
/// (see `_ensureExtractNativeLibs`), otherwise the unaligned uncompressed.so will be rejected by
/// the installer.
///
/// Alignment is implemented through **extra field padding** of the local file header (the same
/// method as zipalign), and the central directory writes **identical** extras - Android's installer
/// will verify the consistency of the local/central header, and if the extra is inconsistent, the
/// installation will be rejected.
class ApkZipOutput {
  final Uint8List bytes;

  /// Central directory start offset (section 1/2 boundary for v2 signatures).
  final int centralDirOffset;

  /// Offset convention after central directory but before EOCD (v2 signatures require 3-segment
  /// boundary).
  final int eocdOffset;

  const ApkZipOutput({
    required this.bytes,
    required this.centralDirOffset,
    required this.eocdOffset,
  });
}

class _Entry {
  final String name;

  /// Uncompressed content (decode path: manifest / arsc / raw).
  final Uint8List? data;

  /// The original compressed stream of the source package (reuse path; when non-null, it is written
  /// directly without recompression).
  final Uint8List? raw;

  /// Compression method of raw path (0=STORE / 8=DEFLATE).
  final int rawMethod;

  /// The raw CRC32 and uncompressed size of the raw path.
  final int rawCrc;
  final int rawSize;

  final bool align4; // Do 4-byte alignment when writing (extra field padding)

  /// Whether the decode path STORED is written out.
  final bool decodeStored;

  _Entry.decode(
    this.name,
    this.data, {
    required bool stored,
    required this.align4,
  }) : raw = null,
       rawMethod = 0,
       rawCrc = 0,
       rawSize = 0,
       decodeStored = stored;

  _Entry.raw(
    this.name,
    this.raw, {
    required this.rawMethod,
    required this.rawCrc,
    required this.rawSize,
  }) : data = null,
       align4 = false,
       decodeStored = false;
}

class ApkZipRewriter {
  /// Parses the original APK and returns the rearranged ZIP.
  ///
  /// [rewriteEntry] allows the caller to rewrite the content by entry name (such as manifest /
  /// arsc), and returns null to indicate that the content remains unchanged.
  ///
  /// The **STORED** entries hit by [recompressStoredEntry] are changed to the decode → DEFLATE
  /// recompression path (the volume gain comes from uncompressed native lib / PNG / tflite, etc.).
  /// It only takes effect for entries with method==STORE - entries that have been DEFLATE
  /// overloaded will only drift or even bounce (lessons from Soda Music 122→131MB) and will always
  /// be reused as they are; `resources.arsc` will be taken over by the needRewrite path
  /// (maintaining STORED+alignment), and the caller does not need to exclude it.
  static ApkZipOutput rewrite(
    Uint8List sourceApk, {
    Uint8List? Function(String name, List<int> data)? rewriteEntry,
    bool Function(String name)? recompressStoredEntry,
  }) {
    final archive = ZipDecoder().decodeBytes(sourceApk, verify: false);
    final entries = <_Entry>[];
    for (final f in archive.files) {
      if (!f.isFile) continue;
      final name = f.name;
      // All old v1 signature products are discarded (including SF/RSA/DSA/EC/MF under META-INF).
      if (_isSignatureFile(name)) continue;

      final needRewrite =
          name == 'AndroidManifest.xml' || name == 'resources.arsc';
      if (needRewrite) {
        final data = Uint8List.fromList(f.content as List<int>);
        final rewritten = rewriteEntry?.call(name, data);
        final useData = rewritten ?? data;
        final isArsc = name == 'resources.arsc';
        entries.add(
          _Entry.decode(name, useData, stored: isArsc, align4: isArsc),
        );
        continue;
      }

      // STORED entries are repressed as per the caller's instructions (decode → DEFLATE).
      if ((recompressStoredEntry?.call(name) ?? false) &&
          (f.compressionType ?? 8) == 0) {
        final data = Uint8List.fromList(f.content as List<int>);
        entries.add(_Entry.decode(name, data, stored: false, align4: false));
        continue;
      }

      // Remaining entries: Prioritize reusing the source packet compressed stream as is (method only supports STORE/DEFLATE).
      final method = f.compressionType ?? 8;
      Uint8List? raw;
      if (method == 0 || method == 8) {
        try {
          final rc = f.rawContent;
          final bytes = rc?.readBytes(rc.length);
          if (bytes != null && bytes.length > 0) {
            raw = bytes.toUint8List();
          }
        } catch (_) {
          raw = null;
        }
      }
      if (raw != null) {
        entries.add(
          _Entry.raw(
            name,
            raw,
            rawMethod: method,
            rawCrc: f.crc32 ?? crc32(raw),
            rawSize: f.size,
          ),
        );
      } else {
        // Tip: After decompressing, press DEFLATE to re-compress (an entry for a rare compression method).
        final data = Uint8List.fromList(f.content as List<int>);
        entries.add(_Entry.decode(name, data, stored: false, align4: false));
      }
    }

    // --- Serialization ---
    final out = BytesBuilder();
    final centralRecords = <Uint8List>[];

    for (final e in entries) {
      Uint8List comp;
      int method;
      int crc;
      int uncompLen;
      if (e.raw != null) {
        comp = e.raw!;
        method = e.rawMethod;
        crc = e.rawCrc;
        uncompLen = e.rawSize;
      } else if (e.decodeStored) {
        comp = e.data!;
        method = 0;
        crc = crc32(e.data!);
        uncompLen = e.data!.length;
      } else {
        final codec = ZLibCodec(raw: true, level: 6);
        comp = Uint8List.fromList(codec.encoder.convert(e.data!));
        method = 8;
        crc = crc32(e.data!);
        uncompLen = e.data!.length;
      }
      final nameBytes = utf8OrLatin(e.name);

      // Alignment: Let the starting offset of entry **data** fall on a multiple of 4.
      Uint8List extra = Uint8List(0);
      if (e.align4) {
        final dataStartNoExtra =
            out.length + 30 + nameBytes.length + 4; // 4 = minimum extra header
        final pad = (4 - (dataStartNoExtra % 4)) % 4;
        final bd = ByteData(4 + pad);
        bd.setUint16(0, 0x0000, Endian.little); // Unknown extra id, parser will skip
        bd.setUint16(2, pad, Endian.little);
        extra = bd.buffer.asUint8List();
      }

      final lfhOffset = out.length;
      final lfh = ByteData(30);
      lfh.setUint32(0, 0x04034b50, Endian.little);
      lfh.setUint16(4, 20, Endian.little); // version needed
      lfh.setUint16(6, 0, Endian.little); // flags
      lfh.setUint16(8, method, Endian.little);
      lfh.setUint16(10, 0, Endian.little); // mod time
      lfh.setUint16(12, 0x21, Endian.little); // mod date (1980-1-1)
      lfh.setUint32(14, crc, Endian.little);
      lfh.setUint32(18, comp.length, Endian.little);
      lfh.setUint32(22, uncompLen, Endian.little);
      lfh.setUint16(26, nameBytes.length, Endian.little);
      lfh.setUint16(28, extra.length, Endian.little);
      out.add(lfh.buffer.asUint8List());
      out.add(nameBytes);
      if (extra.isNotEmpty) out.add(extra);
      out.add(comp);

      // central directory record (extra is exactly the same as local)
      final cd = ByteData(46);
      cd.setUint32(0, 0x02014b50, Endian.little);
      cd.setUint16(4, 20, Endian.little); // version made by
      cd.setUint16(6, 20, Endian.little); // version needed
      cd.setUint16(8, 0, Endian.little);
      cd.setUint16(10, method, Endian.little);
      cd.setUint16(12, 0, Endian.little);
      cd.setUint16(14, 0x21, Endian.little);
      cd.setUint32(16, crc, Endian.little);
      cd.setUint32(20, comp.length, Endian.little);
      cd.setUint32(24, uncompLen, Endian.little);
      cd.setUint16(28, nameBytes.length, Endian.little);
      cd.setUint16(30, extra.length, Endian.little);
      cd.setUint16(32, 0, Endian.little); // comment len
      cd.setUint16(34, 0, Endian.little); // disk number
      cd.setUint16(36, 0, Endian.little); // internal attrs
      cd.setUint32(38, 0, Endian.little); // external attrs
      cd.setUint32(42, lfhOffset, Endian.little);
      final rec = BytesBuilder();
      rec.add(cd.buffer.asUint8List());
      rec.add(nameBytes);
      if (extra.isNotEmpty) rec.add(extra);
      centralRecords.add(rec.toBytes());
    }

    final centralDirOffset = out.length;
    for (final rec in centralRecords) {
      out.add(rec);
    }
    final centralSize = out.length - centralDirOffset;
    final eocdOffset = out.length;

    final eocd = ByteData(22);
    eocd.setUint32(0, 0x06054b50, Endian.little);
    eocd.setUint16(8, entries.length, Endian.little);
    eocd.setUint16(10, entries.length, Endian.little);
    eocd.setUint32(12, centralSize, Endian.little);
    eocd.setUint32(16, centralDirOffset, Endian.little);
    eocd.setUint16(20, 0, Endian.little); // comment len
    out.add(eocd.buffer.asUint8List());

    return ApkZipOutput(
      bytes: out.toBytes(),
      centralDirOffset: centralDirOffset,
      eocdOffset: eocdOffset,
    );
  }

  static bool _isSignatureFile(String name) {
    final upper = name.toUpperCase();
    if (!upper.startsWith('META-INF/')) return false;
    return upper.endsWith('.SF') ||
        upper.endsWith('.RSA') ||
        upper.endsWith('.DSA') ||
        upper.endsWith('.EC') ||
        upper.endsWith('.MF');
  }

  static Uint8List utf8OrLatin(String name) {
    // APK The entry name is always ASCII/UTF-8 (ZIP specification does not set UTF-8 flag when pressing CP437,
    // But APK ecological unity UTF-8; the entry name here does not contain non-ASCII, just use utf8 encoding directly).
    return Uint8List.fromList(name.codeUnits);
  }
}

/// CRC-32 (IEEE 802.3, look-up table method).
int crc32(List<int> data) {
  final table = _crcTable ??= _buildCrcTable();
  var crc = 0xFFFFFFFF;
  for (final b in data) {
    crc = table[(crc ^ b) & 0xFF] ^ (crc >> 8);
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

List<int>? _crcTable;

List<int> _buildCrcTable() {
  final table = List<int>.filled(256, 0);
  for (var i = 0; i < 256; i++) {
    var c = i;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1);
    }
    table[i] = c;
  }
  return table;
}
