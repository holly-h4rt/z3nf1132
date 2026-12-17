// Secure decoding entry for HEIC/HEIF (issue #61).
//
// Flutter engine will fail when encountering a format that Skia does not recognize (camera HEIC/HEIF) on Android.
// `AndroidImageGenerator`: Java `ImageDecoder` full size decoding, **ignored**
// cacheWidth / ResizeImage on the Dart side; once Java throws an exception (out of memory, 10-bit HDR,
// data corruption), the engine is used at android_image_generator.cc:117
// `FML_CHECK(fml::jni::CheckException(env))` assertion failed → SIGABRT.
// This is native abort, and Dart's try/catch / errorBuilder / ImageCache are all out of control.
//
// Therefore, HEIF is never handed over to the engine: it is first down-sampled by the native bridge and decoded into ordinary JPEG, and then decoded by Skia.
// The native bridge catches Throwable internally, and only returns null if it fails (the UI uses errorBuilder to display the format icon).

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';

class HeifDecodeResult {
  const HeifDecodeResult(this.bytes, this.width, this.height);
  final Uint8List bytes;
  final int width;
  final int height;
}

class HeifDecoder {
  static const MethodChannel _channel =
      MethodChannel('com.n1g31.z3nf113/heif_decoder');

  // The same picture will be requested once in the list/grid/viewer with different targetSide; a small amount of cache
  // Recent results to avoid repeated cross-channel decoding while scrolling. The really big cache is left to Flutter imageCache.
  static final Map<String, HeifDecodeResult> _cache = {};
  static const int _kCacheLimit = 12;

  static Future<HeifDecodeResult?> decode(String path, int targetSide) async {
    if (!Platform.isAndroid) return null;
    final side = targetSide.clamp(64, 4096);
    final key = '$path|$side';
    final hit = _cache.remove(key);
    if (hit != null) {
      _cache[key] = hit; // Refresh the LRU position on hit
      return hit;
    }
    try {
      // Use dynamic to take over: StandardMessageCodec solves Map<Object?, Object?>.
      // Directly declaring Map<dynamic, dynamic> will trigger type conversion failure on some versions.
      final dynamic reply = await _channel.invokeMethod<dynamic>(
        'decode',
        <String, dynamic>{'path': path, 'side': side},
      );
      if (reply is! Map) return null;
      final bytes = reply['bytes'];
      if (bytes is! Uint8List || bytes.isEmpty) return null;
      final w = reply['width'];
      final h = reply['height'];
      final result = HeifDecodeResult(
        bytes,
        w is int ? w : 0,
        h is int ? h : 0,
      );
      // When full, the oldest one is eliminated instead of clearing it all: clearing it when scrolling back and forth will cause repeated cross-channel re-decoding.
      if (_cache.length >= _kCacheLimit) {
        _cache.remove(_cache.keys.first);
      }
      _cache[key] = result;
      return result;
    } catch (_) {
      // The channel does not exist (desktop/old version of the native shell), decoding fails: all will be downgraded and will not be thrown to the UI.
      return null;
    }
  }

  /// The original size of HEIF that has been decoded; returns null if not decoded. The "Adapt to
  /// Height" mode relies on it to obtain the size, avoiding the need to decode the entire frame in
  /// order to read the size.
  static ui.Size? cachedSourceSize(String path) {
    for (final entry in _cache.entries) {
      if (entry.key.startsWith('$path|') && entry.value.width > 0) {
        return ui.Size(
          entry.value.width.toDouble(),
          entry.value.height.toDouble(),
        );
      }
    }
    return null;
  }
}

/// HEIF provider for use by `Image(image:...)`.
///
/// The key only consists of path + target side length, ensuring that Flutter imageCache can reuse
/// the decoding results of the same image.
class HeifImage extends ImageProvider<HeifImage> {
  const HeifImage(this.file, {this.targetSide = 2048});

  final File file;
  final int targetSide;

  @override
  Future<HeifImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<HeifImage>(this);

  @override
  ImageStreamCompleter loadImage(
    HeifImage key,
    ImageDecoderCallback decode,
  ) {
    return OneFrameImageStreamCompleter(
      _imageInfo(key, decode),
      informationCollector: () => <DiagnosticsNode>[
        ErrorDescription('Path: ${file.path}'),
      ],
    );
  }

  Future<ImageInfo> _imageInfo(
    HeifImage key,
    ImageDecoderCallback decode,
  ) async {
    final result = await HeifDecoder.decode(file.path, targetSide);
    if (result == null) {
      // Let the page be retried next time instead of leaving the failure result permanently in the imageCache.
      PaintingBinding.instance.imageCache.evict(key);
      throw StateError('HEIF decode failed: ${file.path}');
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(result.bytes);
    final codec = await decode(buffer);
    final frame = await codec.getNextFrame();
    return ImageInfo(image: frame.image, scale: 1.0);
  }

  @override
  bool operator ==(Object other) =>
      other is HeifImage &&
      other.file.path == file.path &&
      other.targetSide == targetSide;

  @override
  int get hashCode => Object.hash(file.path, targetSide);
}

/// Synchronously determine whether the file is of the HEIF family (files without extensions
/// containing encrypted entries).
///
/// Only the first 16 bytes are read; the results are cached according to the path, and the file
/// will not be opened repeatedly when the list is scrolled.
bool isHeifFile(File file) {
  final key = file.path;
  final cached = _heifFlagCache.remove(key);
  if (cached != null) {
    _heifFlagCache[key] = cached; // Refresh the LRU position on hit
    return cached;
  }
  final value = _detectHeifSync(file);
  // When full, the oldest item is eliminated instead of the entire clear: 1024 items fill up quickly when a large directory is scrolled.
  // Full clearing will cause subsequent scrolling to repeatedly open file detection synchronously (synchronous IO stuck source on the build path).
  if (_heifFlagCache.length >= 1024) {
    _heifFlagCache.remove(_heifFlagCache.keys.first);
  }
  _heifFlagCache[key] = value;
  return value;
}

final Map<String, bool> _heifFlagCache = <String, bool>{};

bool _detectHeifSync(File file) {
  final lower = file.path.toLowerCase();
  // AVIF is also an ftyp container, but it has been independently decoded by flutter_avif, so don’t take it away.
  if (lower.endsWith('.avif') || lower.endsWith('.avis')) return false;
  if (lower.endsWith('.heic') ||
      lower.endsWith('.heif') ||
      lower.endsWith('.heix') ||
      lower.endsWith('.hevc')) {
    return true;
  }
  // Common non-HEIF image formats are directly short-circuited: otherwise each.jpg/.png thumbnail must be in build
  // Synchronize open+read once on the path (single time on SD card can last several ms, source of scrolling lag).
  // Magic number detection is reserved only for files with no extension/unknown extension (such as encrypted entries).
  if (lower.endsWith('.jpg') ||
      lower.endsWith('.jpeg') ||
      lower.endsWith('.png') ||
      lower.endsWith('.gif') ||
      lower.endsWith('.webp') ||
      lower.endsWith('.bmp') ||
      lower.endsWith('.svg') ||
      lower.endsWith('.ico') ||
      lower.endsWith('.tif') ||
      lower.endsWith('.tiff')) {
    return false;
  }
  RandomAccessFile? raf;
  try {
    raf = file.openSync(mode: FileMode.read);
    final head = raf.readSync(16);
    if (head.length < 12) return false;
    // ISO BMFF:....ftyp<major brand>; the major brand of AVIF is 'avif', which is not in the table below.
    if (head[4] != 0x66 || // f
        head[5] != 0x74 || // t
        head[6] != 0x79 || // y
        head[7] != 0x70) { // p
      return false;
    }
    final brand = String.fromCharCodes(head.sublist(8, 12));
    return const <String>{
      'heic',
      'heix',
      'hevc',
      'hevx',
      'heim',
      'heis',
      'hevm',
      'hevs',
      'mif1',
      'msf1',
    }.contains(brand);
  } catch (_) {
    return false;
  } finally {
    try {
      raf?.closeSync();
    } catch (_) {}
  }
}

/// Unified image provider factory.
///
/// Non-HEIF goes to `ResizeImage.resizeIfNeeded` - the behavior is exactly the same as
/// `Image.file(cacheWidth:...)`, with zero behavior change for ordinary pictures; HEIF goes to
/// [HeifImage] for safe decoding. There is no native bridge on the desktop, so Skia follows the
/// original logic (the engine's abort will not be triggered).
ImageProvider imageProviderForFile(
  File file, {
  int? cacheWidth,
  int? cacheHeight,
}) {
  if (Platform.isAndroid && isHeifFile(file)) {
    final side = (cacheWidth ?? cacheHeight ?? 2048).clamp(64, 4096);
    return HeifImage(file, targetSide: side);
  }
  // When cacheWidth and cacheHeight are given **at the same time**, ResizeImage defaults to policy=exact
  // Will hard pull the bitmap to the given width × height (BoxFit.fill-like behavior, proportional distortion) - the viewer is full screen
  // Decoding uses the calling method of "both sides = upper limit", and non-square images will be squashed/stretched (issue #77
  // root causes of distortion). Use fit instead: **proportional** scaling within a given side length box. Side-only callers
  // (List thumbnails) behavior unchanged.
  if (cacheWidth != null && cacheHeight != null) {
    return ResizeImage(
      FileImage(file),
      width: cacheWidth,
      height: cacheHeight,
      policy: ResizeImagePolicy.fit,
    );
  }
  return ResizeImage.resizeIfNeeded(cacheWidth, cacheHeight, FileImage(file));
}
