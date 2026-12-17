// ─────────────────────────────────────────────────────────────────────────────
// Unified parsing entry for "creation time" of local files/folders (issue #39)
//
// Why do you have to adjust libc yourself - Want to get the "real creation time" on Android, open Java / Kotlin
// API does not exist, and the following candidates have been verified one by one (android.jar + NDK 28 of compileSdk 37):
// · android.system.Os → only stat/lstat/fstat, no statx
// · android.system.StructStat → only st_atim / st_mtim / st_ctim, no birthtime
// · android.system.StructStatx → does not exist; there are no STATX_* constants in OsConstants
//   · java.nio BasicFileAttributes.creationTime()
// → Equal to mtime on Android, which is why pre-release versions have "creation time = modification time"
// · MediaStore's DATE_ADDED
// → Only "files" are indexed and "folders" are not indexed ⇒ The entire line for folders disappears in v3.4.0 (return this time)
//
// The only reliable source is the birth time of the file system, and you can only use libc's statx(2) + STATX_BTIME.
// bionic exports statx since API 30 (Android 11): NDK's sys/stat.h explicitly marked
// __INTRODUCED_IN(30), this symbol is also confirmed in the libc.so symbol table of API30 (NDK 28 evidence).
// This project's minSdk = 24 ⇒ API 24–29 The entire module will be silently disabled, and the caller will fall back to MediaStore.
//
// ⚠️ The layout of struct statx is calculated field by field according to NDK linux/stat.h (see the constant comment below for offset),
// And use stx_mtime and the modification time from Dart side stat to do **cross self-check** at runtime:
// If it does not match, it means that the layout is inconsistent with the kernel ABI ⇒ Give up directly, and would rather not have it than display the suspicious value.
// ─────────────────────────────────────────────────────────────────────────────

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'webdav_debug_log.dart';

/// Which path the "creation time" is actually taken from (diagnosis/logging only).
enum BirthTimeSource { filesystem, mediaStore, none }

/// Local file/folder "creation time" analysis. See the file header comments for details.
class FileBirthTimeService {
  FileBirthTimeService._();

  // ── statx(2) ABI constant (taken from NDK sysroot's linux/stat.h) ─────────────
  static const int _atFdcwd = -100; // AT_FDCWD
  static const int _statxBtime = 0x800; // STATX_BTIME
  static const int _statxAll = 0xfff; // STATX_ALL = BASIC_STATS | BTIME

  // Byte offset of struct statx (accumulated in linux/stat.h field order, LP64):
  //   stx_mask u32 @0     stx_blksize u32 @4    stx_attributes u64 @8
  //   stx_nlink u32 @16   stx_uid u32 @20       stx_gid u32 @24
  //   stx_mode u16 @28    __spare0 u16 @30
  //   stx_ino u64 @32     stx_size u64 @40      stx_blocks u64 @48
  //   stx_attributes_mask u64 @56
  // Four statx_timestamps, 16B each (s64 tv_sec + u32 tv_nsec + s32 __reserved):
  //   stx_atime @64   stx_btime @80   stx_ctime @96   stx_mtime @112
  // The remaining fields are padded to 256B
  static const int _stxMaskOff = 0;
  static const int _stxBtimeSecOff = 80;
  static const int _stxBtimeNsecOff = 88;
  static const int _stxMtimeSecOff = 112;
  static const int _stxMtimeNsecOff = 120;
  static const int _statxSize = 256;

  /// Layout self-verification tolerance: If the difference in modification time between stx_mtime
  /// and Dart side stat exceeds it, the layout is determined to be inconsistent.
  static const Duration _layoutTolerance = Duration(seconds: 3);

  static bool _probed = false;
  static _StatxFn? _statx;
  static _MallocFn? _malloc;
  static _FreeFn? _free;

  /// Source of the most recent [resolve] actual hit (for diagnostic purposes).
  static BirthTimeSource lastSource = BirthTimeSource.none;

  /// Parsing "creation time": File system birth time takes priority. If it cannot be retrieved, it
  /// will fall back to MediaStore DATE_ADDED. Returns null if neither path is available (hence the
  /// caller hides the row).
  static Future<DateTime?> resolve(
    String path, {
    DateTime? knownModified,
  }) async {
    if (path.isEmpty) {
      lastSource = BirthTimeSource.none;
      return null;
    }
    final DateTime? fromFs = birthTime(path, expectModified: knownModified);
    DateTime? fromStore;
    if (fromFs == null) {
      fromStore = await _mediaStoreDateAdded(path);
    }
    final DateTime? result = fromFs ?? fromStore;
    if (fromFs != null) {
      lastSource = BirthTimeSource.filesystem;
    } else if (result != null) {
      lastSource = BirthTimeSource.mediaStore;
    } else {
      lastSource = BirthTimeSource.none;
    }
    // Used for real machine forensics: see at a glance which path the "creation time" took (enabled=false is no-op)
    WebdavDebugLog.log('[created] source=${lastSource.name} path=$path');
    return result;
  }

  /// The real creation time of the file system (STATX_BTIME from statx).
  ///
  /// Situations that return null (always rolled back/hidden by the caller, never guessed):
  /// Non-Android platform, API < 30 (bionic does not have statx), the path does not exist or has no
  /// access rights, the file system does not provide btime (`stx_mask` does not set STATX_BTIME,
  /// such as some FAT32 external cards), structure layout self-verification fails.
  static DateTime? birthTime(String path, {DateTime? expectModified}) {
    if (path.isEmpty) return null;
    _probe();
    final _StatxFn? statx = _statx;
    final _MallocFn? malloc = _malloc;
    final _FreeFn? free = _free;
    if (statx == null || malloc == null || free == null) return null;

    final Pointer<Void> buf = malloc(_statxSize);
    final List<int> pathBytes = utf8.encode(path);
    final Pointer<Void> cPath = malloc(pathBytes.length + 1);
    if (buf == nullptr || cPath == nullptr) {
      if (buf != nullptr) free(buf);
      if (cPath != nullptr) free(cPath);
      return null;
    }
    try {
      cPath
          .cast<Uint8>()
          .asTypedList(pathBytes.length + 1)
        ..setRange(0, pathBytes.length, pathBytes)
        ..[pathBytes.length] = 0;

      // flags = 0 (AT_STATX_SYNC_AS_STAT); failure is mostly caused by path not existing/no permission/kernel not supporting it
      if (statx(_atFdcwd, cPath, 0, _statxAll, buf) != 0) return null;

      final ByteData bd =
          ByteData.sublistView(buf.cast<Uint8>().asTypedList(_statxSize));

      // ── Layout self-verification: stx_mtime filled in by the kernel must be consistent with the modification time of stat on the Dart side.
      // Otherwise, it means that we have a wrong understanding of the offset of struct statx ⇒ Give up and never return a suspicious value.
      if (expectModified != null) {
        final int mSec = bd.getInt64(_stxMtimeSecOff, Endian.host);
        final int mNsec = bd.getUint32(_stxMtimeNsecOff, Endian.host);
        if (mSec > 0) {
          final DateTime layoutMtime = DateTime.fromMillisecondsSinceEpoch(
            mSec * 1000 + mNsec ~/ 1000000,
          );
          if (layoutMtime.difference(expectModified).abs() > _layoutTolerance) {
            return null;
          }
        }
      }

      // This bit is 0 when the file system does not provide btime (such as some FAT32 external cards)
      final int mask = bd.getUint32(_stxMaskOff, Endian.host);
      if ((mask & _statxBtime) == 0) return null;

      final int sec = bd.getInt64(_stxBtimeSecOff, Endian.host);
      final int nsec = bd.getUint32(_stxBtimeNsecOff, Endian.host);
      if (sec <= 0) return null;
      final DateTime created =
          DateTime.fromMillisecondsSinceEpoch(sec * 1000 + nsec ~/ 1000000);
      if (created.isAfter(DateTime.now().add(const Duration(days: 1)))) {
        return null;
      }
      return created;
    } catch (_) {
      return null;
    } finally {
      free(buf);
      free(cPath);
    }
  }

  /// Parse libc's statx/malloc/free in place, and if it fails, it will permanently stop on the
  /// fallback path.
  static void _probe() {
    if (_probed) return;
    _probed = true;
    // There are no these symbols in the desktop/flutter test environment, so there is no need to touch them.
    if (!Platform.isAndroid) return;
    for (final String? name in const <String?>['libc.so', null]) {
      try {
        final DynamicLibrary lib =
            name == null ? DynamicLibrary.process() : DynamicLibrary.open(name);
        _statx = lib.lookupFunction<_StatxNative, _StatxFn>('statx');
        _malloc = lib.lookupFunction<_MallocNative, _MallocFn>('malloc');
        _free = lib.lookupFunction<_FreeNative, _FreeFn>('free');
        return;
      } catch (_) {
        // API < 30 bionic does not export statx ⇒ Change to the next source; if both fail, the entire system will fail.
      }
    }
    _statx = null;
    _malloc = null;
    _free = null;
  }

  /// DATE_ADDED for native MediaStore (milliseconds). Only files are indexed, **not folders**, so
  /// the folder must not be retrieved; the channel is not registered (old package) or any exception
  /// will also return null.
  static Future<DateTime?> _mediaStoreDateAdded(String path) async {
    try {
      const MethodChannel channel =
          MethodChannel('com.n1g31.z3nf113/root_shizuku');
      final dynamic raw = await channel.invokeMethod<dynamic>(
        'getFileCreationTime',
        <String, dynamic>{'path': path},
      );
      final int millis = raw is int ? raw : 0;
      final int upper =
          DateTime.now().add(const Duration(days: 1)).millisecondsSinceEpoch;
      if (millis > 0 && millis <= upper) {
        return DateTime.fromMillisecondsSinceEpoch(millis);
      }
    } catch (_) {
      // Old package (channel not registered)/any exception ⇒ considered unavailable
    }
    return null;
  }
}

// ── FFI Function signature ──────────────────────────────────────────────────────
// int statx(int dirfd, const char *path, int flags, unsigned mask,
//           struct statx *buf)
typedef _StatxNative = Int32 Function(
  Int32 dirfd,
  Pointer<Void> path,
  Int32 flags,
  Uint32 mask,
  Pointer<Void> buf,
);
typedef _StatxFn = int Function(
  int dirfd,
  Pointer<Void> path,
  int flags,
  int mask,
  Pointer<Void> buf,
);

typedef _MallocNative = Pointer<Void> Function(IntPtr size);
typedef _MallocFn = Pointer<Void> Function(int size);

typedef _FreeNative = Void Function(Pointer<Void> ptr);
typedef _FreeFn = void Function(Pointer<Void> ptr);
