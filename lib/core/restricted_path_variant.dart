/// Restricted directory (/Android/data, /Android/obb for other applications) path variation tool.
///
/// Background: Android external storage is not case-sensitive and relies on the kernel case-fold for fold comparison;
/// Some device kernel case-fold comparisons ignore zero-width characters (U+200B), and FUSE
/// The access control of /Android/{data,obb} is matched by path string. Inject zero-width into restricted components
/// After characters:
/// - Access control string matching mismatch → no longer determined as a restricted directory;
/// - Zero-width characters are folded and ignored during path parsing → still fall on the real directory.
/// The superposition of the two allows the standard file API to directly list directories and read and write content.
///
/// ⚠️ This behavior varies with the device kernel and system version (the variant path on the
/// patched kernel is directly ENOENT), so only "candidate variants + probe read and write" are
/// provided here, and the caller will try them one by one, subject to the actual accessible ones;
/// when all fail, the original channel will be quietly rolled back, without affecting normal path
/// access.
library;

import 'dart:io';

/// Zero-width whitespace (U+200B). Write with escapes to avoid invisible characters in the source code.
const String kZeroWidthSpace = '\u200B';

/// Generates zero-width character variants of `/storage/emulated/0/Android/{data,obb}` restricted
/// paths, ordered by precedence; paths other than this prefix return an empty list.
///
/// The device compatibility of the injection location is different (rear-end/front-end/Android
/// front-end all have tested and available devices), so multiple candidates are given and the
/// caller tries them in sequence.
List<String> androidRestrictedVariants(String path) {
  const base = '/storage/emulated/0/Android/';
  final normalized =
      path.replaceAll(RegExp(r'/+'), '/').replaceAll(RegExp(r'/+$'), '');
  if (!normalized.startsWith(base)) return const [];
  final segs = normalized
      .substring(base.length)
      .split('/')
    ..removeWhere((s) => s.isEmpty);
  if (segs.isEmpty) return const [];
  final head = segs.first; // data / obb
  final tail = segs.length > 1 ? '/${segs.sublist(1).join('/')}' : '';
  return [
    '$base$head$kZeroWidthSpace$tail', // data suffix
    '$base$kZeroWidthSpace$head$tail', // data prefix
    '/storage/emulated/0/$kZeroWidthSpace'
        'Android/$head$tail', // Android front-end
  ];
}

/// Resolve the "readable" path of restricted directory files in the app process.
///
/// Shizuku/root Channel lists the directory and normalizes the path into a clean path
/// (/storage/emulated/0/ Android/data/...), and the icon/thumbnail image must be read according to
/// the path in the unprivileged app process - the clean path will be intercepted by FUSE (errno 13)
/// and no bytes can be read. The zero-width character channel itself has been returned as a variant
/// path and is passed as is; normal paths are also returned as is. Only clean restricted paths will
/// detect candidate variants one by one, and return if a readable one is found; if all fail, the
/// original path will be returned (the caller will take the lead).
Future<String> resolveReadablePath(String path) async {
  // With bypass mark (zero-width character /./): it is a variant path, use it directly.
  if (stripRestrictedVariantMarkers(path) != path) return path;
  final variants = androidRestrictedVariants(path);
  if (variants.isEmpty) return path; // unrestricted path
  for (final variant in variants) {
    try {
      if (await File(variant).exists()) return variant;
    } catch (_) {}
  }
  return path;
}

/// Normalizes subentry paths listed in variant paths back to clean paths.
///
/// The variant parent path prefix is replaced as a whole with the clean parent path; the child file
/// name part is retained as it is - in theory, the child name may legally contain zero-width
/// characters, and no global stripping is performed to avoid accidentally changing the real file
/// name.
String normalizeVariantChildPath(
    String entityPath, String variantPath, String cleanPath) {
  if (variantPath.isNotEmpty && entityPath.startsWith(variantPath)) {
    return cleanPath + entityPath.substring(variantPath.length);
  }
  return entityPath;
}

/// Try copying the restricted file directly with Dart IO in its zero-width character variant. If
/// any mutated path is successfully copied, true will be returned; if all fails (including the file
/// owner 0600 being unreadable), false will be returned, and the caller will fall back to other
/// channels.
Future<bool> tryCopyViaRestrictedVariants(String srcPath, String destPath) async {
  for (final variant in androidRestrictedVariants(srcPath)) {
    try {
      await File(variant).copy(destPath);
      if (File(destPath).existsSync()) return true;
    } catch (_) {}
  }
  return false;
}

/// Strip the "bypass variant" tags (zero-width characters, '/./' components) and restore the
/// standard path.
///
/// The variant path is not visible on the interface (zero-width characters are not displayed). **If
/// the caller uses it to determine restricted directories, the determination will be missed**
/// (`/Android/data` is broken by zero-width characters, `contains('/android/data')` is false), and
/// then the restricted path is handed over to Dart IO - the stat of the app process will be
/// rejected by FUSE and throw `PathAccessException: Exists failed (errno 13)`. Always peel off
/// before judging.
String stripRestrictedVariantMarkers(String path) {
  var s = path.replaceAll(kZeroWidthSpace, '');
  while (s.contains('/./')) {
    s = s.replaceAll('/./', '/');
  }
  return s;
}

/// Detect restricted entry types via variant paths (Dart IO without touching clean paths).
/// Returning null indicates that all candidate variants are inaccessible.
Future<FileSystemEntityType?> typeViaRestrictedVariants(String path) async {
  for (final variant in androidRestrictedVariants(path)) {
    try {
      final t = await FileSystemEntity.type(variant);
      if (t != FileSystemEntityType.notFound) return t;
    } catch (_) {}
  }
  return null;
}

/// Remove restricted entries via variant paths (file unlink / directory recursive removal). If any
/// variant succeeds, it returns true; if all variants fail, it returns false, and the caller falls
/// back to other channels.
///
/// Note: The caller is not required to do stat first before deletion - stat under the restricted
/// path is the intercepted step (`Exists failed`), and the channel availability is detected by this
/// function itself.
Future<bool> tryDeleteViaRestrictedVariants(String path) async {
  for (final variant in androidRestrictedVariants(path)) {
    try {
      final t = await FileSystemEntity.type(variant);
      if (t == FileSystemEntityType.notFound) continue;
      if (t == FileSystemEntityType.directory) {
        await Directory(variant).delete(recursive: true);
      } else {
        await File(variant).delete();
      }
      return true;
    } catch (_) {}
  }
  return false;
}

/// Move the restricted entries to the normal path via the variant path (rename of the same volume
/// only changes metadata, not bytes). Used for "move to app writable directory" scenarios such as
/// "recycle bin"; returns false on failure.
Future<bool> tryRenameViaRestrictedVariants(
    String srcPath, String destPath) async {
  for (final variant in androidRestrictedVariants(srcPath)) {
    try {
      final t = await FileSystemEntity.type(variant);
      if (t == FileSystemEntityType.notFound) continue;
      if (t == FileSystemEntityType.directory) {
        await Directory(variant).rename(destPath);
      } else {
        await File(variant).rename(destPath);
      }
      return true;
    } catch (_) {}
  }
  return false;
}

/// Rename entries from normal paths into restricted paths (variants are applied on the target
/// side). Used for scenarios such as "Recycle Bin Restore to Android/data" where the source is
/// readable and the target is restricted.
Future<bool> tryRenameToRestrictedVariant(
    String srcPath, String destPath) async {
  FileSystemEntityType srcType;
  try {
    srcType = await FileSystemEntity.type(srcPath);
  } catch (_) {
    return false;
  }
  if (srcType == FileSystemEntityType.notFound) return false;
  for (final variant in androidRestrictedVariants(destPath)) {
    try {
      if (srcType == FileSystemEntityType.directory) {
        await Directory(srcPath).rename(variant);
      } else {
        await File(srcPath).rename(variant);
      }
      return true;
    } catch (_) {}
  }
  return false;
}

/// Copy restricted files/directories to normal paths via variant paths (last-level fallback when
/// rename is unavailable). Directory is copied recursively; returns false on failure.
Future<bool> tryCopyTreeViaRestrictedVariants(
    String srcPath, String destPath) async {
  for (final variant in androidRestrictedVariants(srcPath)) {
    try {
      final t = await FileSystemEntity.type(variant);
      if (t == FileSystemEntityType.notFound) continue;
      if (t == FileSystemEntityType.directory) {
        await _copyDirViaVariant(Directory(variant), Directory(destPath));
      } else {
        await File(variant).copy(destPath);
      }
      return true;
    } catch (_) {}
  }
  return false;
}

/// Recursively copy the directory under the variant path: list() The returned subpath has its own
/// variant prefix, and recursively continues the same channel (no longer touching the Dart IO of
/// the clean path).
Future<void> _copyDirViaVariant(Directory src, Directory dest) async {
  if (!dest.existsSync()) {
    dest.createSync(recursive: true);
  }
  await for (final entity in src.list()) {
    final name = entity.path.split('/').last;
    final target = '${dest.path}/$name';
    if (entity is Directory) {
      await _copyDirViaVariant(entity, Directory(target));
    } else if (entity is File) {
      await entity.copy(target);
    }
  }
}

/// Try writing directly to a restricted file with Dart IO in the zero-width character variant
/// (whole file is read and written out). Returns true if any mutation path is written successfully;
/// returns false if all fail.
Future<bool> tryWriteViaRestrictedVariants(
    String srcPath, String destPath) async {
  List<int> bytes;
  try {
    bytes = await File(srcPath).readAsBytes();
  } catch (_) {
    return false;
  }
  for (final variant in androidRestrictedVariants(destPath)) {
    try {
      await File(variant).writeAsBytes(bytes, flush: true);
      return true;
    } catch (_) {}
  }
  return false;
}
