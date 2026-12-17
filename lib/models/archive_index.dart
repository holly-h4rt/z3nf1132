// Compressed package "lightweight index": only retain the pure data fields really needed for the browsing/writing link.
//
// Background (v3.7.7 ANR fix): old link ArchiveService.readArchive() via compute()
// Return the complete Archive object graph of package:archive to the main isolate. ArchiveFile is inherently lazy
// content / InputStream / FileBuffer reference, the entire object graph needs to be deeply copied across the isolation area boundary; large RAR
// (koni_archive will create a new ArchiveFile for each entry) will trigger continuous heap expansion and
// memcpy, shown on the stack as __memcpy_aarch64_simd / scudo::reallocate / realloc followed by
// Lots of libapp.so repeated frames, and eventually Input dispatching timed out.
//
// Now parsing, file name normalization, directory folding, and natural sorting are all completed in the compute isolation area.
// isolate only receives pure data consisting of String / int / bool; press children when browsing the directory
// O(1) hit, no more full table scan + full table sort every time.
//
// This file maintains zero external imports (pure Dart) to safely pass between compartments.

/// A data-only snapshot of a single archive entry (normalized, without any file content/stream
/// references).
class ArchiveEntryInfo {
  const ArchiveEntryInfo({
    required this.name,
    required this.size,
    required this.isFile,
    this.lastModTime,
  });

  /// Normalized internal path: backslash → `/`, remove leading `/` and `./`.
  final String name;
  final int size;
  final bool isFile;

  /// Second-level modification time; null or <= 0 means no valid time.
  final int? lastModTime;
}

/// A "direct child" of a directory (perhaps a directory collapsed from a deep entry).
///
/// Consistent with the old implementation: directory entry size is always 0; a collapsed directory
/// takes the modification time of the first entry that contributed to it.
class ArchiveDirItem {
  const ArchiveDirItem({
    required this.name,
    required this.fullPath,
    required this.isDirectory,
    required this.size,
    this.lastModTime,
  });

  final String name;

  /// Full normalized internal path (with `/` trailing for directories, not for files).
  final String fullPath;
  final bool isDirectory;
  final int size;
  final int? lastModTime;
}

/// Indexes produced by one parse. Safe to pass across isolates: fields are all basic types/simple
/// collections.
class ArchiveIndex {
  const ArchiveIndex({
    required this.entries,
    required this.children,
    this.hasEncryptedEntries = false,
  });

  static const ArchiveIndex empty = ArchiveIndex(
    entries: <ArchiveEntryInfo>[],
    children: <String, List<ArchiveDirItem>>{},
  );

  /// Full number of entries (for decompressing/renaming/pasting etc. write link enumeration
  /// subtree).
  final List<ArchiveEntryInfo> entries;

  /// Directory index: key = internal path of the parent directory (with tail `/`, root is `''`);
  /// value = the direct children of this directory have been sorted according to "directory first +
  /// natural order".
  final Map<String, List<ArchiveDirItem>> children;

  /// ZIP There are encrypted entries in the central directory (for browsing pages to prompt
  /// "password required" in advance). Always false for non-ZIP formats such as.rar/.7z, consistent
  /// with the old zipNeedsPassword behavior.
  final bool hasEncryptedEntries;

  bool get isEmpty => entries.isEmpty;

  List<ArchiveDirItem> childrenOf(String dir) =>
      children[dir] ?? const <ArchiveDirItem>[];

  /// Collect **file** entry names starting with [prefix] (used for writing link expansion directory
  /// tree). [prefix] needs to be normalized without the tail `/`, for example `photos/2024`.
  List<String> fileNamesUnder(String prefix) {
    final match = '$prefix/';
    final out = <String>[];
    for (final e in entries) {
      if (e.isFile && e.name.startsWith(match)) out.add(e.name);
    }
    return out;
  }
}

/// Build directory index from full entries (**call in quarantine**).
///
/// Each entry contributes a direct child to each level of parent directory on its path: `a/b/c.txt`
/// → directory `a/` under root, directory `b/` under directory `a/`, file `c.txt` under directory
/// `a/b/`. After expansion once, the list of subdirectories at all levels is cached, and the entire
/// package is no longer scanned repeatedly when entering a subdirectory.
ArchiveIndex buildArchiveIndex(
  List<ArchiveEntryInfo> entries, {
  bool hasEncryptedEntries = false,
}) {
  // Strictly synonymous with old _buildZipEntries / _currentItems: only **folded directories** by name
  // Deduplication (seenFolders), all file entries are retained even if they have the same name; name cannot be used as a global key.
  // Otherwise, the directory will be swallowed by "file with the same name + directory with the same name".
  final buckets = <String, List<ArchiveDirItem>>{};
  final seenDirs = <String, Set<String>>{};
  void add(String parent, ArchiveDirItem item) {
    final list = buckets.putIfAbsent(parent, () => <ArchiveDirItem>[]);
    if (item.isDirectory &&
        !seenDirs.putIfAbsent(parent, () => <String>{}).add(item.name)) {
      return;
    }
    list.add(item);
  }

  for (final e in entries) {
    final name = e.name;
    if (name.isEmpty) continue;
    var parent = '';
    var start = 0;
    while (start < name.length) {
      final slash = name.indexOf('/', start);
      if (slash < 0) {
        // Last paragraph: consistent with the old _buildZipEntries / _currentItems, a single paragraph will always be
        // File entries (explicit directory entries must end with `/` and will be recognized as directories in the previous round).
        final leaf = name.substring(start);
        if (leaf.isNotEmpty) {
          add(
            parent,
            ArchiveDirItem(
              name: leaf,
              fullPath: name,
              isDirectory: false,
              size: e.size,
              lastModTime: e.lastModTime,
            ),
          );
        }
        break;
      }
      final seg = name.substring(start, slash);
      if (seg.isNotEmpty) {
        final dirPath = name.substring(0, slash + 1);
        add(
          parent,
          ArchiveDirItem(
            name: seg,
            fullPath: dirPath,
            isDirectory: true,
            size: 0,
            lastModTime: e.lastModTime,
          ),
        );
        parent = dirPath;
      }
      start = slash + 1;
    }
  }

  // Lowercase sort key global cache: There are many duplicate name prefixes in the compressed package to avoid duplicating toLowerCase for each comparison.
  final lowerCache = <String, String>{};
  String lowerOf(String s) => lowerCache.putIfAbsent(s, () => s.toLowerCase());

  final children = <String, List<ArchiveDirItem>>{};
  for (final bucket in buckets.entries) {
    final list = bucket.value;
    list.sort((a, b) {
      if (a.isDirectory && !b.isDirectory) return -1;
      if (!a.isDirectory && b.isDirectory) return 1;
      return compareNaturalLower(
        a.name,
        b.name,
        lowerOf(a.name),
        lowerOf(b.name),
      );
    });
    children[bucket.key] = list;
  }

  return ArchiveIndex(
    entries: entries,
    children: children,
    hasEncryptedEntries: hasEncryptedEntries,
  );
}

/// Exactly the same semantics as FileUtils.compareNaturalLower (this file keeps zero imports and is
/// used in the quarantine area, so an independent copy is kept). The lowercase string is
/// precalculated and passed in by the caller; the numerical field is compared bit by bit according
/// to the number of significant digits, and BigInt/substring is not constructed.
int compareNaturalLower(String a, String b, String aLower, String bLower) {
  int i = 0;
  int j = 0;
  while (i < aLower.length && j < bLower.length) {
    final charA = aLower.codeUnitAt(i);
    final charB = bLower.codeUnitAt(j);

    if (_isDigit(charA) && _isDigit(charB)) {
      final startA = i;
      while (i < aLower.length && _isDigit(aLower.codeUnitAt(i))) {
        i++;
      }
      final startB = j;
      while (j < bLower.length && _isDigit(bLower.codeUnitAt(j))) {
        j++;
      }
      final cmp = _compareDigitRuns(aLower, startA, i, bLower, startB, j);
      if (cmp != 0) return cmp;
    } else {
      if (charA != charB) return charA.compareTo(charB);
      i++;
      j++;
    }
  }
  if (i < aLower.length) return 1;
  if (j < bLower.length) return -1;
  return a.compareTo(b);
}

int _compareDigitRuns(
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

bool _isDigit(int codeUnit) => codeUnit >= 48 && codeUnit <= 57;
