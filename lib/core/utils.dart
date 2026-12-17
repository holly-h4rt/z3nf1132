import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:mime/mime.dart';
import 'icon_fonts/broken_icons.dart';
import 'im_suffix.dart' as im_suffix;

class FileUtils {
  static String formatBytes(int bytes, int decimals) {
    if (bytes <= 0) return "0 B";
    const suffixes = ["B", "KB", "MB", "GB", "TB", "PB", "EB", "ZB", "YB"];
    var i = 0;
    double b = bytes.toDouble();
    while (b > 1024) {
      b /= 1024;
      i++;
    }
    return '${b.toStringAsFixed(decimals)} ${suffixes[i]}';
  }

  /// Compact file size (dual window split screen use): Remove the space between the unit and the
  /// number, and remove the B in KB/MB, such as 117.6 KB → 117.6K, 68.1 MB → 68.1M, to further save
  /// horizontal space.
  static String formatBytesCompact(int bytes, int decimals) {
    if (bytes <= 0) return "0B";
    const suffixes = ["B", "K", "M", "G", "T", "P", "E", "Z", "Y"];
    var i = 0;
    double b = bytes.toDouble();
    while (b > 1024) {
      b /= 1024;
      i++;
    }
    return '${b.toStringAsFixed(decimals)}${suffixes[i]}';
  }

  /// Global time/date format preference (written by settings page, read by all formatting functions
  /// such as file list). Defaults to 24-hour + yyyy-MM-dd, consistent with historical behavior.
  static bool use24HourFormat = true;
  static String datePattern = 'yyyy-MM-dd';

  // The DateFormat constructor parses the pattern string, and the list is rebuilt each time × each visible item is new
  // Pure waste; patterns only come from a limited number of user settings, and cached instances are reused by pattern.
  static final Map<String, DateFormat> _dateFormatCache = {};
  static DateFormat _cachedFormat(String pattern) =>
      _dateFormatCache.putIfAbsent(pattern, () => DateFormat(pattern));

  static String formatDate(DateTime date, {bool? use24Hour}) {
    final use24 = use24Hour ?? FileUtils.use24HourFormat;
    final timePattern = use24 ? 'HH:mm' : 'hh:mm a';
    return _cachedFormat('${FileUtils.datePattern}  $timePattern').format(date);
  }

  /// Date only (without time), following the date format set by the user.
  static String formatDateOnly(DateTime date) {
    return _cachedFormat(FileUtils.datePattern).format(date);
  }

  /// Compact date (benchmarked by MT manager): "yy-MM-dd HH:mm" (two-digit year) within this year,
  /// "yy-MM-dd" (time saving) across years. It is 2~6 characters shorter than yyyy-MM-dd HH:mm, so
  /// that the date + time + file size can be displayed completely on the same line. The date part
  /// follows the date format set by the user (yyyy→yy shortened).
  static String formatDateShort(DateTime date, {bool? use24Hour}) {
    final use24 = use24Hour ?? FileUtils.use24HourFormat;
    final timePattern = use24 ? 'HH:mm' : 'hh:mm a';
    final now = DateTime.now();
    final dp = FileUtils.datePattern.replaceAll('yyyy', 'yy');
    if (date.year == now.year) {
      return _cachedFormat('$dp $timePattern').format(date);
    }
    return _cachedFormat(dp).format(date);
  }

  /// Ultra-compact date (dual-window split-screen use): omit the year within this year and only
  /// retain "MM-dd HH:mm", and still display "yy-MM-dd" when the year crosses. In a narrow pane,
  /// the date + time + size can still be displayed completely. The month and day parts follow the
  /// order of the date format set by the user.
  static String formatDateCompact(DateTime date, {bool? use24Hour}) {
    final use24 = use24Hour ?? FileUtils.use24HourFormat;
    final timePattern = use24 ? 'HH:mm' : 'hh:mm a';
    final now = DateTime.now();
    if (date.year == now.year) {
      return _cachedFormat('${_compactMdPattern()} $timePattern').format(date);
    }
    return _cachedFormat(FileUtils.datePattern.replaceAll('yyyy', 'yy')).format(date);
  }

  /// Month-day pattern for the current year portion of an ultra-compact date (in month-day order in
  /// the user's date format).
  static String _compactMdPattern() {
    switch (FileUtils.datePattern) {
      case 'dd/MM/yyyy':
        return 'dd/MM';
      case 'MM/dd/yyyy':
        return 'MM/dd';
      default:
        return 'MM-dd';
    }
  }

  /// Determines whether the artist string is unknown (null, empty, or variations such as
  /// "unknown"/"<unknown>"). The audio plugin on_audio_query returns such a placeholder when
  /// metadata is missing.
  static bool isUnknownArtist(String? artist) {
    if (artist == null || artist.isEmpty) return true;
    final normalized = artist.replaceAll('<', '').replaceAll('>', '').trim().toLowerCase();
    return normalized == 'unknown' || normalized.isEmpty;
  }

  static bool isArchive(String path) {
    final lower = stripImAppendedSuffix(path).toLowerCase();
    return lower.endsWith('.zip') ||
        lower.endsWith('.tar') ||
        lower.endsWith('.tar.gz') ||
        lower.endsWith('.tgz') ||
        lower.endsWith('.tar.bz2') ||
        lower.endsWith('.tbz2') ||
        lower.endsWith('.tar.lz4') ||
        lower.endsWith('.tlz4') ||
        lower.endsWith('.lz4') ||
        lower.endsWith('.tar.zst') ||
        lower.endsWith('.tzst') ||
        lower.endsWith('.zst') ||
        lower.endsWith('.zstd') ||
        lower.endsWith('.gz') ||
        lower.endsWith('.bz2') ||
        lower.endsWith('.7z') ||
        lower.endsWith('.rar') ||
        lower.endsWith('.001') ||
        // Java archives (jar/war/aar/ear) are essentially ZIP, which are given to the browsing channel in the compressed package.
        // Avoid the text editor being stuck by readAsBytes + full decoding of the entire file (issue #84).
        lower.endsWith('.jar') ||
        lower.endsWith('.war') ||
        lower.endsWith('.aar') ||
        lower.endsWith('.ear');
  }

  // ── zip:// virtual path (browse within the compressed package) ──────────────────────────────────
  //
  // Format: `zip://{zip absolute path}|{internalDir}`.
  // internalDir normalization: no leading `/`, ends with `/`; archive root = empty string
  // (i.e. `zip:///a/b.zip|`). Take the **first** `|` to split - use with cryptremote://
  // `|` Separating the connection id and the server path is the same trade-off: the absolute path of the compressed package is almost impossible to contain `|`,
  // The internal directory name can theoretically contain `|`, and it must be ensured that the entire internal directory remains in the second segment.

  /// Construct a zip:// virtual path.
  ///
  /// [internalDir] allows any form to be passed (with/without leading and trailing `/`), unified
  /// and normalized; the compressed package root is passed an empty string.
  static String buildZipVirtualPath(String zipPath, String internalDir) {
    var dir = internalDir.replaceAll('\\', '/');
    while (dir.startsWith('/')) {
      dir = dir.substring(1);
    }
    if (dir.isNotEmpty && !dir.endsWith('/')) {
      dir = '$dir/';
    }
    return 'zip://$zipPath|$dir';
  }

  /// Parses the zip:// virtual path, returning `(zipPath, internalDir)` (internalDir normalized).
  ///
  /// Fault tolerance: When there is no `|` in the path (such as the product of doing p.dirname on
  /// `zip:///a/b.zip`), it is regarded as the root of the compressed package, and the entire tail
  /// is treated as zipPath. The caller no longer needs to check for null.
  static (String, String) parseZipVirtualPath(String virtualPath) {
    final rest = virtualPath.substring('zip://'.length);
    final sep = rest.indexOf('|');
    if (sep < 0) return (rest, '');
    final dir = rest.substring(sep + 1).replaceAll('\\', '/');
    var normalized = dir;
    while (normalized.startsWith('/')) {
      normalized = normalized.substring(1);
    }
    if (normalized.isNotEmpty && !normalized.endsWith('/')) {
      normalized = '$normalized/';
    }
    return (rest.substring(0, sep), normalized);
  }

  /// zip:// The display name of the virtual path entry: the directory first removes the trailing
  /// slash and then takes the last segment (`p.basename` will return an empty string for
  /// `zip://...|dir/`, and UIs such as renaming/dialog boxes require real names). Non-zip:// paths
  /// return null and the caller falls back to p.basename on its own.
  static String? zipEntryDisplayName(String virtualPath) {
    if (!virtualPath.startsWith('zip://')) return null;
    var name = virtualPath.endsWith('/')
        ? virtualPath.substring(0, virtualPath.length - 1)
        : virtualPath;
    final sep = name.indexOf('|');
    if (sep >= 0) name = name.substring(sep + 1);
    if (name.isEmpty || name == '/') return null;
    while (name.endsWith('/')) {
      name = name.substring(0, name.length - 1);
    }
    final segments = name.split('/');
    return segments.isEmpty ? null : segments.last;
  }

  /// Returns a short label (uppercase) in compressed package format for icon display. For
  /// example,.zip → "ZIP",.7z → "7Z",.tar.gz → "TAR.GZ"
  static String getArchiveTypeLabel(String path) {
    final lower = stripImAppendedSuffix(path).toLowerCase();
    if (lower.endsWith('.tar.gz') || lower.endsWith('.tgz')) return 'GZ';
    if (lower.endsWith('.tar.bz2') || lower.endsWith('.tbz2')) return 'BZ2';
    if (lower.endsWith('.tar.lz4') || lower.endsWith('.tlz4')) return 'LZ4';
    if (lower.endsWith('.tar.zst') || lower.endsWith('.tzst')) return 'ZST';
    // single extension
    final ext = effectiveExtension(path);
    switch (ext) {
      case 'zip': return 'ZIP';
      case '7z': return '7Z';
      case 'rar': return 'RAR';
      case 'tar': return 'TAR';
      case 'gz': return 'GZ';
      case 'bz2': return 'BZ2';
      case 'xz': return 'XZ';
      case 'zst':
      case 'zstd': return 'ZST';
      case 'lz4': return 'LZ4';
      case 'iso': return 'ISO';
      case 'cab': return 'CAB';
      case '001': return '001';
      default: return ext.toUpperCase();
    }
  }

  static bool isTextOrCode(String path) {
    // IM appends the suffix (`note.txt.1`) to normalization first: otherwise the extension determination and MIME sniffing will be mismatched.
    final normalized = stripImAppendedSuffix(path);
    final lower = normalized.toLowerCase();

    // "The content is text, MIME but looks like audio and video" format (.m3u /.srt /.lrc...): they click
    // The only way to go is the built-in text editor, and the type system must treat text equally - otherwise the icon will be
    // Notes and colors are audio colors and are also counted in the audio category (a relic of GitHub issue #43).
    if (isTextDespiteMediaMime(path)) return true;

    // Fallback for files without extension (e.g. hosts)
    final filename = _lastSegment(normalized);
    if (!filename.contains('.') && filename.isNotEmpty) {
      return true;
    }

    const exts = [
      '.txt', '.md', '.json', '.xml', '.py', '.js', '.ts', '.dart', '.html', '.css',
      '.scss', '.java', '.kt', '.cpp', '.c', '.h', '.hpp', '.cs', '.php', '.rb', '.go',
      '.rs', '.swift', '.sql', '.yaml', '.yml', '.ini', '.cfg', '.conf', '.sh', '.bat',
      '.ps1', '.cmd', '.env', '.log', '.csv', '.tsv', '.properties', '.gradle', '.pom', '.err'
    ];
    for (final ext in exts) {
      if (lower.endsWith(ext)) return true;
    }
    final mime = lookupMimeType(normalized);
    return mime != null && mime.startsWith('text/');
  }

  /// The content is definitely plain text, but MIME will be misjudged by the mime library as an
  /// extension of `audio/*` / `application/*` (playlist/subtitles/lyrics/cuesheet).
  ///
  /// Typical trap: `.m3u` → `audio/x-mpegurl`. If you only press MIME to dispatch, clicking on a
  /// playlist will drop into the audio player; and the "Open with → Open with this application"
  /// path will no longer pop up the type selector because `_tryOpenBuiltInDirectly` has been
  /// "successfully opened" ⇒ The user can no longer click to enter the built-in text editor, and
  /// can only change the suffix to `.txt` first and then change it back (GitHub issue #43).
  ///
  /// ⚠️ The caller must evaluate it before the MIME branch of image / video / audio, otherwise it
  /// will not be evaluated.
  static const List<String> textDespiteMediaMimeExtensions = <String>[
    // Playlist (MIME mostly audio/* or application/*)
    '.m3u',
    '.m3u8',
    '.pls',
    '.asx',
    '.ram',
    '.xspf',
    '.wpl',
    // subtitles/lyrics/cuesheet
    '.srt',
    '.vtt',
    '.sbv',
    '.ass',
    '.ssa',
    '.lrc',
    '.cue',
  ];

  /// Whether it is in the format of "the content is text, but MIME looks like audio and video". IM
  /// append suffix ignored.
  static bool isTextDespiteMediaMime(String path) {
    final lower = stripImAppendedSuffix(path).toLowerCase();
    return textDespiteMediaMimeExtensions.any((ext) => lower.endsWith(ext));
  }

  /// Is it worth giving an "Open with text editor" entry in the file menu?
  ///
  /// Compressed packages and image, audio and video exclusions - they have stronger dedicated
  /// viewers, and hanging a text entry is just noise. The rest are all given: the built-in editor
  /// originally states that "any file can be viewed as text", but what the user wants is "it can be
  /// edited without changing.m3u to.txt" (GitHub issue #43).
  ///
  /// ⚠️ `isTextDespiteMediaMime` must be ranked before `isAudio` and so on: `.m3u`'s MIME is
  /// `audio/x-mpegurl`, and the media class will be judged first and it will be accidentally
  /// killed.
  static bool canOpenAsText(String path) {
    if (isArchive(path)) return false;
    if (isTextDespiteMediaMime(path)) return true;
    if (isImage(path) || isVideo(path) || isAudio(path)) return false;
    return true;
  }

  static bool isImage(String path) {
    // `photo.jpg.1` → `photo.jpg`: Without this step, MIME sniffing and suffix judgment will be mismatched.
    final normalized = stripImAppendedSuffix(path);
    final lower = normalized.toLowerCase();

    if (lower.endsWith('.3ds') ||
        lower.endsWith('.svg') ||
        lower.endsWith('.psd') ||
        lower.endsWith('.tiff') ||
        lower.endsWith('.tif') ||
        lower.endsWith('.xcf')) {
      return false;
    }
    final mimeType = lookupMimeType(normalized);
    if (mimeType != null && mimeType.startsWith('image/')) {
      final lowerMime = mimeType.toLowerCase();
      if (lowerMime.contains('x-3ds') ||
          lowerMime.contains('svg') ||
          lowerMime.contains('photoshop') ||
          lowerMime.contains('tiff') ||
          lowerMime.contains('xcf') ||
          lowerMime.contains('gimp')) {
        return false;
      }
      return true;
    }
    return lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.bmp') ||
        lower.endsWith('.avif') ||
        lower.endsWith('.heic') ||
        lower.endsWith('.heif') ||
        lower.endsWith('.ico') ||
        lower.endsWith('.raw');
  }

  /// Is it SVG. `isImage` deliberately excludes SVG, so each location needs to be judged
  /// separately; IM appended suffix has been ignored (`icon.svg.1` → true).
  static bool isSvg(String path) => effectiveExtensionWithDot(path) == '.svg';

  static bool isVideo(String path) {
    final normalized = stripImAppendedSuffix(path);
    final mimeType = lookupMimeType(normalized);
    if (mimeType != null && mimeType.startsWith('video/')) return true;
    final lower = normalized.toLowerCase();
    // Be consistent with the category page (media_provider._videoExtensions) to avoid browsing the page
    // rmvb/rm/wmv/3gp/m4v/asf/f4v etc. are misjudged as unknown format.
    return lower.endsWith('.mp4') ||
        lower.endsWith('.ts') ||
        lower.endsWith('.mts') ||
        lower.endsWith('.mkv') ||
        lower.endsWith('.webm') ||
        lower.endsWith('.avi') ||
        lower.endsWith('.mov') ||
        lower.endsWith('.flv') ||
        lower.endsWith('.wmv') ||
        lower.endsWith('.3gp') ||
        lower.endsWith('.m4v') ||
        lower.endsWith('.rmvb') ||
        lower.endsWith('.rm') ||
        lower.endsWith('.asf') ||
        lower.endsWith('.f4v');
  }

  static bool isAudio(String path) {
    // The format "The content is text, MIME looks like audio and video" must be excluded first: `.m3u`'s MIME is
    // `audio/x-mpegurl`, it is not ruled out that it will bring a bunch of downstreams together - the list icon changes to a musical note +
    // Audio color, audio cover extraction from text files, and also included in audio classification/filtering
    // (Similar to GitHub issue #43: MIME Misjudgments seep into all layers of the UI).
    if (isTextDespiteMediaMime(path)) return false;
    final normalized = stripImAppendedSuffix(path);
    final mimeType = lookupMimeType(normalized);
    if (mimeType != null && mimeType.startsWith('audio/')) return true;
    final lower = normalized.toLowerCase();
    // Keep it consistent with the category page (media_provider._audioExtensions) and complete amr/mid/midi.
    return lower.endsWith('.mp3') ||
        lower.endsWith('.wav') ||
        lower.endsWith('.m4a') ||
        lower.endsWith('.ogg') ||
        lower.endsWith('.flac') ||
        lower.endsWith('.aac') ||
        lower.endsWith('.wma') ||
        lower.endsWith('.opus') ||
        lower.endsWith('.amr') ||
        lower.endsWith('.mid') ||
        lower.endsWith('.midi');
  }

  /// Determine whether it is a document file (not picture/video/audio/compressed package/APK)
  static bool isDocument(String path) {
    if (isImage(path) || isVideo(path) || isAudio(path) || isArchive(path)) return false;
    // Playlist/Subtitles/Lyrics: The content is plain text and is included in the document (consistent with "Click to open with a text editor").
    // Must be written after isAudio exclusion - isAudio already returns false for these extensions.
    if (isTextDespiteMediaMime(path)) return true;
    final ext = effectiveExtension(path);
    const docExts = [
      'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx',
      'txt', 'md', 'json', 'xml', 'html', 'htm', 'csv',
      'log', 'yaml', 'yml', 'ini', 'cfg', 'conf', 'properties',
      'py', 'js', 'ts', 'dart', 'java', 'kt', 'cpp', 'c', 'h',
      'hpp', 'cs', 'php', 'rb', 'go', 'rs', 'swift', 'sql',
      'sh', 'bat', 'cmd', 'ps1', 'env', 'gradle',
    ];
    return docExts.contains(ext);
  }

  // ── Extension normalization: IM appended sequence-number suffix (`.apk.1`) ────────────────────────
  //
  // QQ / WeChat / TIM When a file with the same name already exists in the target directory, the new file will be renamed to
  // "Original name. Serial number" - typically `app.apk` is passed to `app.apk.1`. at this time
  // `p.extension()` / `endsWith('.apk')` all fail: icons, categories, thumbnails,
  // The opening method and installation entry cannot be recognized (`.apk.1` will also be used as a zip bundle to decompress and install).
  //
  // Here we strip off the additional paragraphs (`.1`... `.9999`) that contain "pure numbers at the end and an extension before the period":
  //   - `app.apk.1` → `app.apk`、`movie.mp4.2` → `movie.mp4`
  // - **Preserve** `.001` leading zeros (real extension of zip volume)
  // - **Do not strip** `README.1`: There is no extension before the dot. It may be the user's real file name, no guess.
  // - The end of `archive.tar.gz` is not a number, so it will not be affected naturally.

  /// Whether the file name has a sequence-number suffix appended by IM (such as `app.apk.1`).
  ///
  /// It is implemented in `im_suffix.dart` (pure string logic, no Flutter dependency). It is only
  /// forwarded here to ensure that the application layer and the pure logic module share the same
  /// set of rules and there are no two implementations.
  static bool hasImAppendedSuffix(String name) =>
      im_suffix.hasImAppendedSuffix(name);

  /// Remove the sequence-number suffix added by IM; if there is no such suffix, it will be returned
  /// as it is (full path is supported, only the last segment is processed).
  static String stripImAppendedSuffix(String path) =>
      im_suffix.stripImAppendedSuffix(path);

  /// The last segment of the path (compatible with both `/` and `\` delimiters).
  static String _lastSegment(String path) => im_suffix.lastPathSegment(path);

  /// Get the file name extension (including dots, lowercase), and return an empty string if there
  /// is no extension.
  ///
  /// The sequence-number suffix appended by IM has been automatically ignored: `app.apk.1` →
  /// `.apk`. Leading dots do not count as extensions (`.nomedia` → empty string).
  static String effectiveExtensionWithDot(String path) =>
      im_suffix.effectiveExtensionWithDot(path);

  /// Get the file name extension (excluding dots, lowercase), and return an empty string if there
  /// is no extension. `app.apk.1` → `apk`
  static String effectiveExtension(String path) =>
      im_suffix.effectiveExtension(path);

  /// Get the file name extension (including dots, lowercase), and return an empty string if there
  /// is no extension.
  static String _extOf(String name) => effectiveExtensionWithDot(name);

  /// For classification synchronization: document extension collection (consistent with
  /// MediaProvider scanning).
  static const List<String> syncDocumentExtensions = [
    '.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx',
    '.txt', '.csv', '.odt', '.ods', '.odp', '.rtf', '.epub',
  ];
  static const List<String> syncArchiveExtensions = ['.zip', '.tar', '.gz', '.bz2', '.rar', '.7z'];
  static const List<String> syncApkExtensions = ['.apk', '.xapk', '.apks', '.aab'];

  static bool isSyncDocumentFile(String name) => syncDocumentExtensions.contains(_extOf(name));
  static bool isSyncArchiveFile(String name) => syncArchiveExtensions.contains(_extOf(name));
  static bool isSyncApkFile(String name) => syncApkExtensions.contains(_extOf(name));

  /// Returns the "file name filter" of a certain category (English category name), which is used to download
  /// only files identified by this category during remote → local synchronization. Consistent with
  /// MediaProvider's scan filtering.
  static bool Function(String name) categoryFileFilter(String categoryLabel) {
    switch (categoryLabel) {
      case 'Images':
      case 'Screenshots':
        return (name) => isSvg(name) || isImage(name);
      case 'Videos':
        return isVideo;
      case 'Audio':
        return isAudio;
      case 'Documents':
        return isSyncDocumentFile;
      case 'Archives':
        return isSyncArchiveFile;
      case 'APKs':
        return isSyncApkFile;
      case 'Download':
      default:
        return (_) => true;
    }
  }

  /// Returns a short label (uppercase) in image format, used for icon display. For example.jpg →
  /// "JPG",.png → "PNG"
  static String getImageTypeLabel(String path) {
    final lower = stripImAppendedSuffix(path).toLowerCase();
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'JPG';
    if (lower.endsWith('.png')) return 'PNG';
    if (lower.endsWith('.webp')) return 'WEBP';
    if (lower.endsWith('.gif')) return 'GIF';
    if (lower.endsWith('.bmp')) return 'BMP';
    if (lower.endsWith('.avif')) return 'AVIF';
    if (lower.endsWith('.heic')) return 'HEIC';
    if (lower.endsWith('.heif')) return 'HEIF';
    // Bottom line: Capitalize the extension
    final ext = effectiveExtension(path);
    return ext.length <= 4 ? ext.toUpperCase() : ext.substring(0, 4).toUpperCase();
  }

  /// Returns the document-formatted short label (uppercase) used for icon display. For example,.pdf
  /// → "PDF",.docx → "DOCX"
  static String getDocumentTypeLabel(String path) {
    final ext = effectiveExtension(path);
    return ext.length <= 4 ? ext.toUpperCase() : ext.substring(0, 4).toUpperCase();
  }

  /// Installation package class extension (including bundle). The difference from
  /// [syncApkExtensions] is that there are more `.apkm`.
  static const List<String> installPackageExtensions = [
    '.apk', '.xapk', '.apks', '.apkm', '.aab',
  ];

  /// Determine whether it is an installation package (Android application package). IM append
  /// suffix (`app.apk.1`) ignored.
  static bool isInstallPackage(String path) =>
      installPackageExtensions.contains(effectiveExtensionWithDot(path));

  /// Returns a short label (uppercase) in the format of the installation package, used for icon
  /// display. For example,.apk → "APK",.apks → "APKS",.xapk → "XAPK"
  static String getInstallPackageTypeLabel(String path) {
    final ext = effectiveExtension(path);
    const labels = {
      'apk': 'APK',
      'xapk': 'XAPK',
      'apks': 'APKS',
      'apkm': 'APKM',
      'aab': 'AAB',
    };
    return labels[ext] ?? (ext.length <= 4 ? ext.toUpperCase() : ext.substring(0, 4).toUpperCase());
  }

  /// You can try to extract the installation package extension of the **original application icon**
  /// from the package.
  ///
  /// Differences from [installPackageExtensions]: **Deliberately does not include `.aab`** - AAB is
  /// the upload format submitted to the app store. PackageManager cannot parse the launcher icon,
  /// and inclusion will only run a native call in vain.
  static const List<String> apkIconExtensions = ['.apk', '.xapk', '.apks', '.apkm'];

  /// Whether it should try to extract and render the original app icon from the installation
  /// package (common to list items/grids/category pages).
  ///
  /// ⚠️ You must go to [effectiveExtensionWithDot]: IM (QQ / WeChat) renames the duplicated file to
  /// `app.apk.1`. After `endsWith('.apk')` all become invalid, the icon will return to the common
  /// APK icon - this is how "it has been identified as an installation package, but the icon is not
  /// rendered" (the same normalization is used for classification determination, and the two must
  /// be consistent).
  static bool canExtractApkIcon(String path) =>
      apkIconExtensions.contains(effectiveExtensionWithDot(path));

  /// Returns a short label (uppercase) in video format, used for icon display. For example,.mp4 →
  /// "MP4",.mkv → "MKV"
  static String getVideoTypeLabel(String path) {
    final ext = effectiveExtension(path);
    const labels = {
      'mp4': 'MP4',
      'mkv': 'MKV',
      'webm': 'WEBM',
      'avi': 'AVI',
      'mov': 'MOV',
      'flv': 'FLV',
      'ts': 'TS',
      'mts': 'MTS',
      'm4v': 'M4V',
      '3gp': '3GP',
      'wmv': 'WMV',
    };
    return labels[ext] ?? (ext.length <= 4 ? ext.toUpperCase() : ext.substring(0, 4).toUpperCase());
  }

  /// Returns a short label (uppercase) in audio format for use in icon display. For example,.mp3 →
  /// "MP3",.flac → "FLAC"
  static String getAudioTypeLabel(String path) {
    final ext = effectiveExtension(path);
    const labels = {
      'mp3': 'MP3',
      'wav': 'WAV',
      'm4a': 'M4A',
      'ogg': 'OGG',
      'oga': 'OGA',
      'flac': 'FLAC',
      'aac': 'AAC',
      'wma': 'WMA',
      'opus': 'OPUS',
      'amr': 'AMR',
    };
    return labels[ext] ?? (ext.length <= 4 ? ext.toUpperCase() : ext.substring(0, 4).toUpperCase());
  }

  static IconData getIconForFile(String path) {
    final ext = effectiveExtension(path);
    if (isArchive(path)) return Broken.box;
    if (isImage(path)) return Broken.image;
    if (isVideo(path)) return Broken.video;
    if (isAudio(path)) return Broken.music;
    
    // Document format
    switch (ext) {
      case 'pdf': return Broken.document;
      case 'doc': case 'docx': return Broken.document;
      case 'xls': case 'xlsx': return Icons.table_chart;
      case 'ppt': case 'pptx': return Icons.slideshow;
      case 'txt': return Icons.description_outlined;
      case 'md': return Icons.article_outlined;
      case 'json': return Icons.data_object;
      case 'xml': return Icons.code;
      case 'html': case 'htm': return Icons.web;
      case 'csv': return Icons.table_chart;
      case 'log': return Icons.receipt_long;
      case 'db': case 'sqlite': case 'sqlite3': return Icons.storage;
      case 'apk': case 'aab': return Icons.android_rounded;
      case 'sh': case 'bat': case 'cmd': return Icons.terminal;
      case 'py': case 'js': case 'ts': case 'dart': case 'java': case 'kt': case 'cpp': case 'c': case 'h': case 'hpp': case 'cs': case 'php': case 'rb': case 'go': case 'rs': case 'swift': return Icons.code;
      case 'sql': return Icons.storage_outlined;
      case 'yaml': case 'yml': return Icons.settings;
      case 'exe': case 'msi': return Icons.settings_applications;
      case 'zip': case 'rar': case '7z': return Broken.box;
    }
    
    if (isTextOrCode(path)) return Icons.description_outlined;
    
    // unknown format
    return Icons.insert_drive_file_outlined;
  }
  
  static Color getColorForFile(String path, BuildContext context) {
    final ext = effectiveExtension(path);
    if (isImage(path)) return Colors.purple;
    if (isVideo(path)) return Colors.red.shade700;
    if (isAudio(path)) return Colors.teal.shade700;
    
    switch (ext) {
      case 'pdf': return Colors.red.shade700;
      case 'doc': case 'docx': return Colors.blue.shade700;
      case 'xls': case 'xlsx': return Colors.green.shade700;
      case 'ppt': case 'pptx': return Colors.orange.shade700;
      case 'txt': return Colors.blue.shade700;
      case 'md': return Colors.grey.shade700;
      case 'json': return Colors.amber.shade700;
      case 'xml': return Colors.orange.shade600;
      case 'html': case 'htm': return Colors.orange;
      case 'csv': return Colors.green.shade600;
      case 'db': case 'sqlite': case 'sqlite3': return Colors.indigo;
      case 'apk': case 'aab': return Colors.green;
      case 'sh': case 'bat': case 'cmd': return Colors.grey.shade700;
      case 'py': case 'js': case 'ts': case 'dart': case 'java': case 'kt': case 'cpp': case 'c': case 'h': case 'hpp': case 'cs': case 'php': case 'rb': case 'go': case 'rs': case 'swift': return Colors.cyan.shade700;
      case 'sql': return Colors.blue.shade600;
      case 'yaml': case 'yml': return Colors.pink.shade600;
      case 'exe': case 'msi': return Colors.blue.shade800;
      case 'log': return Colors.grey;
      // Compressed package format - different colors in different formats
      case 'zip': return Colors.orange.shade700;
      case 'rar': return Colors.red.shade700;
      case '7z': return Colors.purple.shade700;
      case 'tar': return Colors.brown.shade700;
      case 'gz': return Colors.green.shade700;
      case 'bz2': return Colors.blue.shade700;
      case 'xz': return Colors.cyan.shade700;
      case 'iso': return Colors.grey.shade700;
      case 'cab': return Colors.indigo.shade700;
      case 'deb': return Colors.orange.shade600;
      case 'rpm': return Colors.red.shade600;
      case 'dmg': return Colors.blueGrey.shade700;
      case 'wim': return Colors.teal.shade600;
    }
    
    if (isTextOrCode(path)) return Colors.blue.shade700;
    
    // unknown format
    return Colors.grey.shade500;
  }

  static IconData getFolderIcon(String option) {
    switch (option) {
      case 'solid': return Icons.folder;
      case 'rounded': return Icons.folder_rounded;
      case 'special': return Icons.folder_special_rounded;
      case 'snippet': return Icons.snippet_folder_rounded;
      case 'outlined': return Icons.folder_outlined;
      case 'broken':
      default:
        return Broken.folder;
    }
  }

  static int compareNatural(String a, String b) =>
      compareNaturalLower(a, b, a.toLowerCase(), b.toLowerCase());

  /// Exactly the same semantics as [compareNatural], but the lowercase string is precomputed and
  /// passed in by the caller: O(n log n) toLowerCase string allocations are saved when sorting
  /// large directories. Numeric fields are sorted according to "significant digits → bit-by-bit
  /// comparison", and BigInt/substring is no longer constructed (the old implementation parse
  /// BigInt for each comparison, and sorting thousands of files and directories is a hotspot for
  /// main thread lag).
  static int compareNaturalLower(String a, String b, String aLower, String bLower) {
    int i = 0;
    int j = 0;

    while (i < aLower.length && j < bLower.length) {
      final int charA = aLower.codeUnitAt(i);
      final int charB = bLower.codeUnitAt(j);

      if (_isDigit(charA) && _isDigit(charB)) {
        final int startA = i;
        while (i < aLower.length && _isDigit(aLower.codeUnitAt(i))) {
          i++;
        }
        final int startB = j;
        while (j < bLower.length && _isDigit(bLower.codeUnitAt(j))) {
          j++;
        }
        final cmp = _compareDigitRuns(aLower, startA, i, bLower, startB, j);
        if (cmp != 0) return cmp;
      } else {
        if (charA != charB) {
          return charA.compareTo(charB);
        }
        i++;
        j++;
      }
    }

    if (i < aLower.length) return 1;
    if (j < bLower.length) return -1;
    return a.compareTo(b);
  }

  /// Numerical comparison of two pure numeric strings [startA, endA) / [startB, endB), zero
  /// assignment. When the values are equal, they are ordered by the original length (those with
  /// fewer leading zeros come first), consistent with the old BigInt implementation; if the values
  /// and the original lengths are equal, 0 is returned, and the caller continues to compare
  /// subsequent characters.
  static int _compareDigitRuns(
      String a, int startA, int endA, String b, int startB, int endB) {
    var sa = startA;
    var sb = startB;
    while (sa < endA - 1 && a.codeUnitAt(sa) == 0x30) {
      sa++;
    }
    while (sb < endB - 1 && b.codeUnitAt(sb) == 0x30) {
      sb++;
    }
    final lenA = endA - sa;
    final lenB = endB - sb;
    if (lenA != lenB) return lenA.compareTo(lenB);
    for (var k = 0; k < lenA; k++) {
      final d = a.codeUnitAt(sa + k) - b.codeUnitAt(sb + k);
      if (d != 0) return d;
    }
    return (endA - startA).compareTo(endB - startB);
  }

  static bool _isDigit(int codeUnit) {
    return codeUnit >= 48 && codeUnit <= 57;
  }
}

/// Find a non-conflicting name for [desired] within [existing] (the name of an existing entry in
/// the target directory).
///
/// `a.txt` → `a (1).txt` → `a (2).txt`... (same style as local `_getUniquePath`). The remote
/// directory cannot be detected by "whether the path exists" (one request for each file is too
/// expensive). It can only be judged by the name set in the directory list. Therefore, a cost
/// function is extracted for local/remote pasting links to share and test individually.
///
/// The same applies to directories (without extension): `Movies` → `Movies (1)`.
String uniqueNameAgainst(Set<String> existing, String desired) {
  if (!existing.contains(desired)) return desired;
  final dot = desired.lastIndexOf('.');
  // The leading dot (`.nomedia`) does not count as an extension; `a.txt` / `Movies` are split by base+ext.
  final hasExt = dot > 0 && dot < desired.length - 1;
  final base = hasExt ? desired.substring(0, dot) : desired;
  final ext = hasExt ? desired.substring(dot) : '';
  var counter = 1;
  while (true) {
    final candidate = '$base ($counter)$ext';
    if (!existing.contains(candidate)) return candidate;
    counter++;
  }
}
