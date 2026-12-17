/// IM (QQ / WeChat / TIM) adds the **pure string** normalization logic of the sequence-number
/// suffix.
///
/// Background: These IMs will rename the newly uploaded file to "original name.sequence number"
/// when a file with the same name already exists in the target directory - typically `app.apk` is
/// passed to `app.apk.1`. At this time, `p.extension()` / `endsWith('.apk')` are all invalid:
/// icons, categories, thumbnails, opening methods, and installation entrances cannot be recognized
/// (`.apk.1` will also be used as a zip bundle to decompress and install).
///
/// Rules: Strip off the additional paragraphs with "pure numbers at the end and an extension before the period" (`.1`... `.9999`)
///   - `app.apk.1` → `app.apk`、`movie.mp4.2` → `movie.mp4`
/// - **Preserve** `.001` leading zeros (real extension of zip volume)
/// - **Do not strip** `README.1`: There is no extension before the dot. It may be the user's real file name, no guess.
/// - The end of `archive.tar.gz` is not a number, so it will not be affected naturally.
///
/// This file **does not rely on Flutter** and facilitates the reuse and unit testing of pure logic
/// modules such as `remote_media_playlist.dart` (see test/core/im_suffix_extension_test.dart). The
/// application layer uniformly uses the static method of the same name on `FileUtils` (internal
/// delegation goes here).
library;

/// The last segment of the path (compatible with both `/` and `\` delimiters).
String lastPathSegment(String path) {
  final slash = path.lastIndexOf('/');
  final backslash = path.lastIndexOf('\\');
  final cut = slash > backslash ? slash : backslash;
  return path.substring(cut + 1);
}

/// Whether the file name has a sequence-number suffix appended by IM (such as `app.apk.1`).
bool hasImAppendedSuffix(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return false;
  final tail = name.substring(dot + 1);
  if (tail.isEmpty || tail.length > 4) return false;
  // Leading zeros (`.001`) are never stripped: that is the real extension of the zip/rar volume.
  if (tail.startsWith('0')) return false;
  for (var i = 0; i < tail.length; i++) {
    final c = tail.codeUnitAt(i);
    if (c < 0x30 || c > 0x39) return false;
  }
  // It must be "name.extension.sequence number" - there must be an extension before the dot before it can be considered as IM addition.
  return name.substring(0, dot).contains('.');
}

/// Remove the sequence-number suffix added by IM; if there is no such suffix, it will be returned
/// as it is (full path is supported, only the last segment is processed).
String stripImAppendedSuffix(String path) {
  final name = lastPathSegment(path);
  if (!hasImAppendedSuffix(name)) return path;
  return path.substring(0, path.length - name.length) +
      name.substring(0, name.lastIndexOf('.'));
}

/// Get the file name extension (including dots, lowercase), and return an empty string if there is
/// no extension.
///
/// The sequence-number suffix appended by IM has been automatically ignored: `app.apk.1` → `.apk`.
/// Leading dots do not count as extensions (`.nomedia` → empty string).
String effectiveExtensionWithDot(String path) {
  final name = lastPathSegment(stripImAppendedSuffix(path));
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return '';
  return name.substring(dot).toLowerCase();
}

/// Get the file name extension (excluding dots, lowercase), and return an empty string if there is
/// no extension. `app.apk.1` → `apk`
String effectiveExtension(String path) {
  final ext = effectiveExtensionWithDot(path);
  return ext.isEmpty ? '' : ext.substring(1);
}
