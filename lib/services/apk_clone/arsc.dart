import 'dart:convert';
import 'dart:typed_data';

/// resources.arsc Rewrite (pure Dart).
///
/// Two types of rewriting:
/// 1. ResTablePackage(0x0200) The package name in the header (fixed length 256 bytes UTF-16 array, overwritten in place).
/// 2. The string value in the global string pool (the first sub-chunk in ResTable, 0x0001)——
/// The provider `android:authorities` of an individual application is written in the form of a resource reference.
/// (@string/xxx), the real value is stored in the string pool, the AXML layer cannot be changed, it must be here
/// Rewrite, otherwise the installation will report "package conflict".
///
/// After the string pool is rebuilt, the chunk size will change ⇒ all subsequent chunk
/// displacements. Security basis: All offsets in the table are **relative offsets** -
/// typeStrings/keyStrings of ResTable_package relative to the package chunk starting point count,
/// and string references are all indexed. The only thing that needs to be corrected synchronously
/// is the total size field in the ResTable header.
class ArscRewriter {
  /// Change the names of all packages in [bytes] to [newPackage], and rewrite the strings in the
  /// global string pool that are equal to [originalPackage] or prefixed by it as new package names.
  ///
  /// Return a new byte array; return it unchanged if the structure is abnormal or no changes are
  /// needed.
  static Uint8List rewrite(
    Uint8List bytes,
    String originalPackage,
    String newPackage,
  ) {
    final bd = ByteData.sublistView(bytes);
    if (bd.getUint16(0, Endian.little) != 0x0002) return bytes;

    // ResTable is the only top-level chunk; package(0x0200) and global string pool(0x0001)
    // They are all its sub-chunks, traversed starting from the header.
    final tableHeaderSize = bd.getUint16(2, Endian.little);
    int off = tableHeaderSize;
    var changed = false;
    while (off + 8 <= bytes.length) {
      final type = bd.getUint16(off, Endian.little);
      final size = bd.getUint32(off + 4, Endian.little);
      if (size < 8 || off + size > bytes.length) break;
      if (type == 0x0200) {
        // ResTablePackage: header(8) + id(4) + name(128 * u16) + ...
        _writePackageName(bd, off + 12, newPackage);
        changed = true;
      }
      off += size;
    }
    if (!changed) return bytes;

    final pooled = _rewriteGlobalStringPool(bytes, originalPackage, newPackage);
    return pooled ?? bytes;
  }

  /// Rewrite the string value containing the original package name in the global string pool.
  /// Returns null if no changes are needed (the caller will keep the original bytes).
  static Uint8List? _rewriteGlobalStringPool(
    Uint8List bytes,
    String originalPackage,
    String newPackage,
  ) {
    final bd = ByteData.sublistView(bytes);
    // The ResTable header is fixed at 12 bytes, and the first sub-chunk after it is the global string pool.
    const poolBase = 12;
    if (bd.getUint16(0, Endian.little) != 0x0002) return null;
    if (bd.getUint16(poolBase, Endian.little) != 0x0001) return null;

    final headerSize = bd.getUint16(poolBase + 2, Endian.little);
    final chunkSize = bd.getUint32(poolBase + 4, Endian.little);
    final stringCount = bd.getUint32(poolBase + 8, Endian.little);
    final styleCount = bd.getUint32(poolBase + 12, Endian.little);
    final flags = bd.getUint32(poolBase + 16, Endian.little);
    final stringsStart = bd.getUint32(poolBase + 20, Endian.little);
    final stylesStart = bd.getUint32(poolBase + 24, Endian.little);
    final isUtf8 = (flags & 0x100) != 0;
    if (chunkSize <= 0 || poolBase + chunkSize > bytes.length) return null;

    // Decode the entire string.
    final offsets = List<int>.filled(stringCount, 0);
    final strings = List<String?>.filled(stringCount, null);
    var dirty = false;
    for (var i = 0; i < stringCount; i++) {
      offsets[i] = bd.getUint32(poolBase + headerSize + i * 4, Endian.little);
      final abs = poolBase + stringsStart + offsets[i];
      strings[i] = _decodeString(bd, abs, isUtf8);
      final s = strings[i]!;
      if (s == originalPackage || s.startsWith('$originalPackage.')) {
        strings[i] = s == originalPackage
            ? newPackage
            : newPackage + s.substring(originalPackage.length);
        dirty = true;
      }
    }
    if (!dirty) return null;

    // Recode + rebuild offset table.
    final encoded = <Uint8List>[];
    final newOffsets = List<int>.filled(stringCount, 0);
    var rawDataLen = 0;
    for (var i = 0; i < stringCount; i++) {
      newOffsets[i] = rawDataLen;
      final enc = _encodeString(strings[i]!, isUtf8);
      encoded.add(enc);
      rawDataLen += enc.length;
    }

    // Offset area = string offset table (stringCount) + style offset table (styleCount), total
    // (stringCount+styleCount)*4 bytes; followed by string data. Both are required
    // 4-byte alignment, otherwise subsequent data will be misaligned, and Android will report "style offsets extend
    // past style data start」。
    final offsetTableBytes = (stringCount + styleCount) * 4;
    var dataBase = headerSize + offsetTableBytes;
    dataBase += (4 - (dataBase % 4)) % 4;
    final dataPad = (4 - (rawDataLen % 4)) % 4;

    // The style area (stylesStart..chunkSize) is retained as it is: the internal relative offset is self-consistent,
    // The string index referenced by span is unchanged.
    final stylesLen = stylesStart > 0 && stylesStart < chunkSize
        ? chunkSize - stylesStart
        : 0;
    final styleOffsetTableLen = styleCount * 4;

    final newChunkSize = dataBase + rawDataLen + dataPad + stylesLen;

    final out = Uint8List(newChunkSize);
    final obd = ByteData.sublistView(out);

    // Header: Type/header length remains unchanged, size/stringsStart is updated, and the remaining fields are retained.
    // (out is the pool chunk itself, the field offset is relative to the starting point of the pool, and poolBase is no longer added.)
    out.setRange(0, headerSize, bytes, poolBase);
    obd.setUint16(2, headerSize, Endian.little);
    obd.setUint32(4, newChunkSize, Endian.little);
    obd.setUint32(8, stringCount, Endian.little);
    obd.setUint32(12, styleCount, Endian.little);
    obd.setUint32(20, dataBase, Endian.little);
    if (stylesLen > 0) {
      obd.setUint32(24, dataBase + rawDataLen + dataPad, Endian.little);
    }

    // String offset table.
    for (var i = 0; i < stringCount; i++) {
      obd.setUint32(headerSize + i * 4, newOffsets[i], Endian.little);
    }
    // The style offset table is copied unchanged (immediately after the string offset table).
    if (styleOffsetTableLen > 0) {
      out.setRange(
        headerSize + stringCount * 4,
        headerSize + stringCount * 4 + styleOffsetTableLen,
        bytes,
        poolBase + headerSize + stringCount * 4,
      );
    }
    var p = dataBase;
    for (final enc in encoded) {
      out.setRange(p, p + enc.length, enc);
      p += enc.length;
    }
    // The data area is tail-aligned and zero-padded.
    for (var i = 0; i < dataPad; i++) {
      out[p + i] = 0;
    }
    p += dataPad;
    if (stylesLen > 0) {
      out.setRange(p, p + stylesLen, bytes, poolBase + stylesStart);
    }

    // Splicing: bytes before the pool + bytes after the new pool + bytes after the pool, and the total ResTable size is corrected.
    final delta = newChunkSize - chunkSize;
    final result = Uint8List(bytes.length + delta);
    result.setRange(0, poolBase, bytes);
    result.setRange(poolBase, poolBase + newChunkSize, out);
    result.setRange(
      poolBase + newChunkSize,
      result.length,
      bytes,
      poolBase + chunkSize,
    );
    final rbd = ByteData.sublistView(result);
    rbd.setUint32(4, rbd.getUint32(4, Endian.little) + delta, Endian.little);
    return result;
  }

  static String _decodeString(ByteData bd, int abs, bool utf8Pool) {
    var p = abs;
    if (utf8Pool) {
      int varint8() {
        final b0 = bd.getUint8(p++);
        if (b0 & 0x80 != 0) {
          return ((b0 & 0x7F) << 8) | bd.getUint8(p++);
        }
        return b0;
      }

      varint8(); // u16 number of characters (including surrogate pair count difference, ignored here)
      final byteLen = varint8();
      final units = <int>[];
      for (var i = 0; i < byteLen; i++) {
        units.add(bd.getUint8(p + i));
      }
      return utf8.decode(units, allowMalformed: true);
    } else {
      int varint16() {
        final b0 = bd.getUint16(p, Endian.little);
        p += 2;
        if (b0 & 0x8000 != 0) {
          final b1 = bd.getUint16(p, Endian.little);
          p += 2;
          return ((b0 & 0x7FFF) << 16) | b1;
        }
        return b0;
      }

      final u16len = varint16();
      return String.fromCharCodes([
        for (var i = 0; i < u16len; i++) bd.getUint16(p + i * 2, Endian.little),
      ]);
    }
  }

  static Uint8List _encodeString(String s, bool utf8Pool) {
    if (utf8Pool) {
      final u8 = utf8.encode(s);
      final lenHead = _varint8(s.length) + _varint8(u8.length);
      final out = Uint8List(lenHead.length + u8.length + 1);
      var p = 0;
      for (final b in lenHead) {
        out[p++] = b;
      }
      out.setRange(p, p + u8.length, u8);
      out[out.length - 1] = 0;
      return out;
    } else {
      final headLen = s.length < 0x8000 ? 2 : 4;
      final bd = ByteData(headLen + s.length * 2 + 2);
      var p = 0;
      // Length varint (1-2 u16).
      if (s.length < 0x8000) {
        bd.setUint16(p, s.length, Endian.little);
        p += 2;
      } else {
        bd.setUint16(p, 0x8000 | (s.length >> 16), Endian.little);
        bd.setUint16(p + 2, s.length & 0xFFFF, Endian.little);
        p += 4;
      }
      for (var i = 0; i < s.length; i++) {
        bd.setUint16(p + i * 2, s.codeUnitAt(i), Endian.little);
      }
      bd.setUint16(p + s.length * 2, 0, Endian.little);
      return bd.buffer.asUint8List();
    }
  }

  static List<int> _varint8(int v) {
    if (v < 0x80) return [v];
    return [0x80 | (v >> 8), v & 0xFF];
  }

  /// Write UTF-16 package name in [offset] (null terminated, remaining cleared). Maximum 128
  /// characters.
  static void _writePackageName(ByteData bd, int offset, String name) {
    for (var i = 0; i < 128; i++) {
      bd.setUint16(
        offset + i * 2,
        i < name.length ? name.codeUnitAt(i) : 0,
        Endian.little,
      );
    }
  }

  /// Read the package name from ARSC (for debugging/verification).
  static String? readPackageName(Uint8List bytes) {
    final bd = ByteData.sublistView(bytes);
    if (bd.getUint16(0, Endian.little) != 0x0002) return null;
    int off = bd.getUint16(2, Endian.little);
    while (off + 8 <= bytes.length) {
      final type = bd.getUint16(off, Endian.little);
      final size = bd.getUint32(off + 4, Endian.little);
      if (size < 8 || off + size > bytes.length) break;
      if (type == 0x0200) {
        final units = <int>[];
        for (var i = 0; i < 128; i++) {
          final u = bd.getUint16(off + 12 + i * 2, Endian.little);
          if (u == 0) break;
          units.add(u);
        }
        return utf8.decode(
          utf8.encode(String.fromCharCodes(units)),
          allowMalformed: true,
        );
      }
      off += size;
    }
    return null;
  }
}
