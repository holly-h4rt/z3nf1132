import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'recycle_bin_service.dart';

/// Collects the final digest from chunked hashing ([Hash.startChunkedConversion]
/// emits only one Digest).
class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// Scanning and cleanup implementation for finding duplicate files on the
/// **Storage** page.
///
/// ## Matching criteria
/// 1. Group files by **size** first: files of different sizes cannot be
///    identical, and size checks are very inexpensive.
/// 2. Compute the full **SHA-256 digest** only for same-size candidates; files
///    are considered duplicates only when their digests match.
///    ⇒ Files with different contents are never mistakenly marked as duplicates
///    just because their names differ.
/// 3. Sort each group by modification time, newest first. When cleaning up, the
///    **newest copy is recommended to keep**, while older copies are selected
///    (the user requested that old files be recommended for deletion).
///
/// ## Scan scope and pruning
/// The default root is the internal storage root. Skip hidden directories,
/// `Android/{data,obb}`, app cache directories, the recycle bin, Windows system
/// directories, and small files below [minFileSize] (thumbnails and cached icons
/// would otherwise produce huge numbers of meaningless duplicates and slow down
/// the scan).
///
/// ## Guarantees
/// Scanning and hashing run in a separate isolate and report progress as they
/// proceed, so the UI thread is not blocked. Exceptions are never propagated:
/// a scan failure should mean "no duplicates found," not become a new source of
/// crashes.
class DuplicateScanService {
  DuplicateScanService._();

  /// Files smaller than this size are excluded from scans (64 KB by default).
  static const int defaultMinFileSize = 64 * 1024;

  /// The currently running isolate (used to stop a scan when leaving the page).
  static Isolate? _activeIsolate;
  static Completer<DupScanResult>? _activeCompleter;

  /// Stop the active scan (called when the user navigates back).
  ///
  /// A full-storage hash scan can take tens of seconds. Once the page is closed,
  /// its result is no longer needed, so the isolate must stop promptly and
  /// release CPU and I/O resources instead of continuing to drain the battery.
  static void cancelActive() {
    _activeIsolate?.kill(priority: Isolate.immediate);
    final c = _activeCompleter;
    if (c != null && !c.isCompleted) {
      c.complete(const DupScanResult(groups: [], scanned: 0, candidates: 0));
    }
    _activeIsolate = null;
    _activeCompleter = null;
  }

  /// Scan for duplicate files.
  ///
  /// [onProgress] is called once per batch of files (`scanned` is the number of
  /// files traversed; `candidates` is the number that reached the hashing stage).
  static Future<DupScanResult> scan({
    String? rootPath,
    int minFileSize = defaultMinFileSize,
    void Function(int scanned, int candidates)? onProgress,
  }) async {
    final root = (rootPath == null || rootPath.isEmpty)
        ? '/storage/emulated/0'
        : rootPath;
    // Keep only one scan isolate at a time; stop the old one if a scan is
    // triggered again (for example, by repeated refresh taps).
    cancelActive();
    final port = ReceivePort();
    final completer = Completer<DupScanResult>();
    _activeCompleter = completer;
    Isolate? isolate;
    try {
      isolate = await Isolate.spawn(
        _scanEntry,
        <Object>[port.sendPort, root, minFileSize],
        errorsAreFatal: true,
      );
      _activeIsolate = isolate;
      port.listen((message) {
        if (message is Map && message['progress'] == true) {
          final scanned = message['scanned'] as int? ?? 0;
          final candidates = message['candidates'] as int? ?? 0;
          onProgress?.call(scanned, candidates);
          return;
        }
        if (message is List) {
          if (!completer.isCompleted) {
            completer.complete(_resultFromWire(message));
          }
        } else if (message is Map && message['error'] != null) {
          if (!completer.isCompleted) {
            completer.complete(const DupScanResult(groups: [], scanned: 0, candidates: 0));
          }
        }
      });
      return await completer.future;
    } catch (_) {
      return const DupScanResult(groups: [], scanned: 0, candidates: 0);
    } finally {
      if (identical(_activeIsolate, isolate)) {
        _activeIsolate = null;
        _activeCompleter = null;
      }
      if (!completer.isCompleted) {
        completer.complete(
          const DupScanResult(groups: [], scanned: 0, candidates: 0),
        );
      }
      port.close();
      isolate?.kill(priority: Isolate.immediate);
    }
  }

  /// Delete the specified files (or move them to the recycle bin) and return
  /// the number of bytes actually freed.
  ///
  /// Files are handled individually, so a failure (file in use / no permission)
  /// does not affect the others. When the recycle bin is enabled,
  /// [RecycleBinService.moveToTrash] is preferred so the user can undo the action.
  static Future<DupCleanResult> deleteFiles(List<DupFile> files) async {
    var deleted = 0;
    var freed = 0;
    var failed = 0;
    final useTrash = RecycleBinService.isEnabled();
    for (final f in files) {
      try {
        if (useTrash) {
          await RecycleBinService.moveToTrash(f.path);
        } else {
          final file = File(f.path);
          if (!file.existsSync()) continue;
          await file.delete();
        }
        deleted++;
        freed += f.size;
      } catch (_) {
        failed++;
      }
    }
    return DupCleanResult(deleted: deleted, freedBytes: freed, failed: failed);
  }

  // ---------------------------------------------------------------------------
  // Isolate-side implementation
  // ---------------------------------------------------------------------------

  static void _scanEntry(List<Object> args) {
    final sendPort = args[0] as SendPort;
    final root = args[1] as String;
    final minSize = args[2] as int;
    try {
      final wire = _scanSync(root, minSize, sendPort);
      sendPort.send(wire);
    } catch (e) {
      sendPort.send(<String, Object?>{'error': e.toString()});
    }
  }

  /// Scan implementation (synchronous; runs in an isolate).
  ///
  /// The return value must be a **data-only structure that can be cloned
  /// across isolates**:
  /// `[ {size:int, files:[{path:String, size:int, modified:int}]}, ... ]`
  static List<Object?> _scanSync(String root, int minSize, SendPort progress) {
    final bySize = <int, List<List<Object>>>{};
    var scanned = 0;
    var lastTick = 0;
    var hashTick = 0;

    void walk(Directory dir) {
      List<FileSystemEntity> entries;
      try {
        entries = dir.listSync(followLinks: false);
      } catch (_) {
        return;
      }
      for (final e in entries) {
        final name = p.basename(e.path);
        if (name.startsWith('.')) continue;
        if (e is Directory) {
          if (_skipDir(e.path, name)) continue;
          walk(e);
        } else if (e is File) {
          scanned++;
          try {
            final size = e.lengthSync();
            if (size >= minSize) {
              bySize
                  .putIfAbsent(size, () => <List<Object>>[])
                  .add(<Object>[
                e.path,
                size,
                e.statSync().modified.millisecondsSinceEpoch,
              ]);
            }
          } catch (_) {}
          if (scanned - lastTick >= 200) {
            lastTick = scanned;
            progress.send(<String, Object?>{
              'progress': true,
              'scanned': scanned,
              'candidates': 0,
            });
          }
        }
      }
    }

    final rootDir = Directory(root);
    if (!rootDir.existsSync()) return <Object?>[];
    walk(rootDir);

    // Only files with the same size and more than one entry are worth hashing.
    final candidates = <int, List<List<Object>>>{};
    var candidateCount = 0;
    bySize.forEach((size, list) {
      if (list.length > 1) {
        candidates[size] = list;
        candidateCount += list.length;
      }
    });

    final groups = <Object?>[];
    var hashed = 0;
    candidates.forEach((size, list) {
      final buckets = <String, List<List<Object>>>{};
      for (final entry in list) {
        final path = entry[0] as String;
        String digest;
        try {
          final d = _sha256OfFile(File(path));
          if (d == null) continue;
          digest = d;
        } catch (_) {
          continue;
        }
        buckets.putIfAbsent(digest, () => <List<Object>>[]).add(entry);
        hashed++;
        if (hashed - hashTick >= 50) {
          hashTick = hashed;
          progress.send(<String, Object?>{
            'progress': true,
            'scanned': scanned,
            'candidates': hashed,
          });
        }
      }
      buckets.forEach((_, files) {
        if (files.length < 2) return;
        // Within each group, sort newest first (the first item is the
        // recommended copy to keep).
        files.sort((a, b) => (b[2] as int).compareTo(a[2] as int));
        groups.add(<String, Object?>{
          'size': size,
          'files': files
              .map((f) => <String, Object?>{
                    'path': f[0] as String,
                    'size': f[1] as int,
                    'modified': f[2] as int,
                  })
              .toList(),
        });
      });
    });

    // Sort by reclaimable size, largest first, so users see the best cleanup
    // opportunities at the top.
    groups.sort((a, b) {
      final ga = (a as Map)['files'] as List;
      final gb = (b as Map)['files'] as List;
      final sa = ((a)['size'] as int) * (ga.length - 1);
      final sb = ((b)['size'] as int) * (gb.length - 1);
      return sb.compareTo(sa);
    });

    return <Object?>[groups, scanned, candidateCount];
  }

  /// Compute SHA-256 in chunks (1 MB buffer).
  ///
  /// Calling `readAsBytesSync()` on a huge file such as a 4K video can consume
  /// hundreds of megabytes of memory at once and may exhaust the isolate.
  /// Chunked reading keeps memory use constant, with negligible speed difference.
  static String? _sha256OfFile(File file) {
    RandomAccessFile? raf;
    try {
      raf = file.openSync();
      final sink = _DigestSink();
      final out = sha256.startChunkedConversion(sink);
      final buf = Uint8List(1 << 20);
      while (true) {
        final n = raf.readIntoSync(buf);
        if (n <= 0) break;
        out.add(n == buf.length ? buf : Uint8List.sublistView(buf, 0, n));
      }
      out.close();
      return sink.value?.toString();
    } catch (_) {
      return null;
    } finally {
      try {
        raf?.closeSync();
      } catch (_) {}
    }
  }

  /// Prune directories whose files should not be included in duplicate scans.
  static bool _skipDir(String path, String name) {
    if (name.startsWith('.')) return true;
    if (name == 'node_modules') return true;
    final norm = path.replaceAll('\\', '/');
    // System-private directories: ordinary apps cannot read them, and users
    // should not be advised to delete files from them.
    if (norm.endsWith('/Android/data') || norm.endsWith('/Android/obb')) {
      return true;
    }
    // App caches and intermediate artifacts (handled by Junk Cleanup instead of
    // being included in duplicate-file results).
    const cacheDirs = <String>[
      '/storage/emulated/0/Z3nF113/cache',
      '/storage/emulated/0/Z3nF113/RemoteDecrypted',
      '/storage/emulated/0/Z3nF113/apk_install',
      '/storage/emulated/0/Z3nF113/apk_extract',
      '/storage/emulated/0/Z3nF113/crash',
    ];
    for (final d in cacheDirs) {
      if (norm == d) return true;
    }
    // Exclude files in the recycle bin (the user has already decided to remove them).
    if (norm == RecycleBinService.trashDirectoryPath) return true;
    // Windows system directories (for desktop debugging; avoids scans being
    // overwhelmed by hundreds of thousands of files such as those in AppData).
    const winSkip = <String>{
      'AppData',
      'Application Data',
      'Windows',
      'Program Files',
      'Program Files (x86)',
      'ProgramData',
      r'$Recycle.Bin',
      'System Volume Information',
    };
    if (winSkip.contains(name) &&
        (Platform.isWindows)) {
      return true;
    }
    return false;
  }

  static DupScanResult _resultFromWire(List<Object?> wire) {
    if (wire.length < 3) {
      return const DupScanResult(groups: [], scanned: 0, candidates: 0);
    }
    final rawGroups = wire[0] as List? ?? const [];
    final groups = <DupGroup>[];
    for (final g in rawGroups) {
      final map = g as Map;
      final size = map['size'] as int? ?? 0;
      final files = <DupFile>[];
      for (final f in (map['files'] as List? ?? const [])) {
        final fm = f as Map;
        files.add(DupFile(
          path: fm['path'] as String? ?? '',
          size: fm['size'] as int? ?? size,
          modified: DateTime.fromMillisecondsSinceEpoch(
            fm['modified'] as int? ?? 0,
          ),
        ));
      }
      if (files.length > 1) groups.add(DupGroup(size: size, files: files));
    }
    return DupScanResult(
      groups: groups,
      scanned: wire[1] as int? ?? 0,
      candidates: wire[2] as int? ?? 0,
    );
  }
}

/// An entry for a duplicate file.
class DupFile {
  final String path;
  final int size;
  final DateTime modified;

  const DupFile({
    required this.path,
    required this.size,
    required this.modified,
  });

  String get name => p.basename(path);

  /// Parent directory (shown in the list to provide context when files share a name).
  String get directory => p.dirname(path);
}

/// A group of files with identical contents ([files] are sorted newest first).
class DupGroup {
  final int size;
  final List<DupFile> files;

  const DupGroup({required this.size, required this.files});

  /// Reclaimable bytes in this group: the total size of all copies except one.
  int get wastedBytes => size * (files.length - 1);

  /// The recommended copy to keep (the most recently modified one).
  DupFile get keeper => files.first;
}

/// Scan results.
class DupScanResult {
  final List<DupGroup> groups;
  final int scanned;
  final int candidates;

  const DupScanResult({
    required this.groups,
    required this.scanned,
    required this.candidates,
  });

  bool get isEmpty => groups.isEmpty;

  int get totalWasted => groups.fold(0, (sum, g) => sum + g.wastedBytes);

  int get totalFiles => groups.fold(0, (sum, g) => sum + g.files.length);
}

/// Cleanup results.
class DupCleanResult {
  final int deleted;
  final int freedBytes;
  final int failed;

  const DupCleanResult({
    required this.deleted,
    required this.freedBytes,
    required this.failed,
  });
}
