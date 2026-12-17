import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:archive/archive_io.dart';
import 'package:dart_lz4/dart_lz4.dart';
import 'package:charset/charset.dart';
import 'package:just_zstd/just_zstd.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../providers/file_manager_provider.dart';
import '../services/root_shizuku_service.dart';
import 'archive_service.dart';
import 'package:provider/provider.dart';
import '../core/navigator_key.dart';
import '../ui/widgets/background_operation_progress_dialog.dart';

/// Used to aggregate file/empty directory structure and total size during compression (one-time
/// statistics before streaming compression to avoid listing again each time)
class _CompressionPlan {
  final List<_FileEntry> files;
  final List<String> emptyDirs;
  final int totalFileCount;
  final int totalByteCount;
  _CompressionPlan(this.files, this.emptyDirs, this.totalFileCount, this.totalByteCount);
}

/// Throttle packaging: Avoid sending each round of SendPort (every byte block/every file), and
/// control it at an interval of ~100ms. Otherwise, high-frequency cross-isolate backhaul will cause
/// the main isolate queue to accumulate and get stuck.
class _ProgressThrottler {
  final SendPort sendPort;
  /// Progress interval conversion: When multi-tasking (file-by-file compression), the single task
  /// progress [0,1] is linearly mapped to [progBase, progBase + progSpan], so that the total
  /// progress bar advances continuously across tasks. The default value is 0.0 / 1.0, which means
  /// no translation, and the single-package mode behavior is exactly the same as before.
  final double progBase;
  final double progSpan;
  int _lastSentMs = 0;
  double _lastProgress = -1;
  String _lastFile = '';
  int _lastIndex = -1;
  int _lastBytes = -1;
  int _lastFileBytes = -1;
  _ProgressThrottler(this.sendPort, {this.progBase = 0.0, this.progSpan = 1.0});

  void send(double progress, String currentFile,
      {bool force = false,
      int bytesProcessed = 0,
      int totalBytes = 0,
      int currentFileBytes = 0,
      int currentFileTotal = 0,
      int currentIndex = 0,
      int totalFiles = 0}) {
    final scaled = (progBase + progress * progSpan).clamp(0.0, 1.0);
    final now = DateTime.now().millisecondsSinceEpoch;
    final bool changed = (scaled - _lastProgress).abs() > 0.001 ||
        currentFile != _lastFile ||
        currentIndex != _lastIndex ||
        (bytesProcessed - _lastBytes).abs() > 1024 * 1024 ||
        (currentFileBytes - _lastFileBytes).abs() > 256 * 1024;
    if (!force && !changed) return;
    if (!force && now - _lastSentMs < 100 && scaled < 0.999) return;
    _lastSentMs = now;
    _lastProgress = scaled;
    _lastFile = currentFile;
    _lastIndex = currentIndex;
    _lastBytes = bytesProcessed;
    _lastFileBytes = currentFileBytes;
    sendPort.send({
      'status': 'progress',
      'progress': scaled,
      'currentFile': currentFile,
      'bytesProcessed': bytesProcessed,
      'totalBytes': totalBytes,
      'currentFileBytes': currentFileBytes,
      'currentFileTotal': currentFileTotal,
      'currentIndex': currentIndex,
      'totalFiles': totalFiles,
    });
  }
}

/// Streaming copies a large file into blocks to the destination (input/output is an abstract "block
/// write" callback) to avoid readAsBytes / writeAsBytes crashing OOM when the file is large (>2GB
/// or RAM is limited). Single block 1 MB; progress is accumulated by bytes during the copy process.
const int _kChunkSize = 1024 * 1024; // 1 MiB

/// Write the contents of ArchiveFile to the output file in streaming chunks to avoid memory peaks
/// caused by one-time writeAsBytes for large files. The content of ArchiveFile may be `List<int>`
/// or the internal InputStream implementation; here it is uniformly extracted and written out in
/// blocks. [onChunkWritten] Callback once every time a block is written (written is the number of
/// bytes written in the current file), used for the current file progress loop.
Future<void> _streamWriteArchiveFile(dynamic content, File outFile,
    {int chunkSize = _kChunkSize, void Function(int written)? onChunkWritten}) async {
  final sink = outFile.openWrite();
  try {
    if (content is List<int>) {
      final bytes = content;
      if (bytes.length <= chunkSize) {
        if (bytes.isNotEmpty) {
          sink.add(bytes);
          onChunkWritten?.call(bytes.length);
        }
      } else {
        for (int i = 0; i < bytes.length; i += chunkSize) {
          final end = (i + chunkSize > bytes.length) ? bytes.length : i + chunkSize;
          sink.add(Uint8List.fromList(bytes.sublist(i, end)));
          onChunkWritten?.call(end);
          await sink.flush();
          await Future<void>.delayed(Duration.zero);
        }
      }
    } else if (content is InputStreamBase) {
      // The old implementation only handles List<int>, encountering "streaming content" (such as InputStreamBase entries)
      // Will silently write out 0-byte files - the same source as the feedback "all decompressed are 0 bytes",
      // Here we add block reading and writing.
      int written = 0;
      while (!content.isEOS) {
        final bytes = content.readBytes(chunkSize).toUint8List();
        if (bytes.isEmpty) break;
        sink.add(bytes);
        written += bytes.length;
        onChunkWritten?.call(written);
        await sink.flush();
        await Future<void>.delayed(Duration.zero);
      }
    }
    await sink.flush();
  } finally {
    await sink.close();
  }
}

/// Unpack the [src] compressed package into a temporary TAR file through the "Streaming Decoder",
/// replacing the old readAsBytes + decodeBytes whole package memory solution. Returns the path to
/// the temporary TAR file (caller is responsible for deletion).
Future<String> _streamDecompressToTar(File src, String format, _ProgressThrottler t) async {
  final tmpDir = Directory.systemTemp;
  final tarTmp = File(p.join(tmpDir.path, 'z3nf113_extract_${DateTime.now().millisecondsSinceEpoch}.tar'));
  final total = src.lengthSync();
  final lower = src.path.toLowerCase();

  try {
    if (lower.endsWith('.tar.gz') || lower.endsWith('.tgz')) {
      // tar.gz: Robust version of streaming gunzip (compatible with GBK FNAME / multi-member), the entire package does not reside in the whole process
      t.send(0.08, 'Decoding tar.gz wrapper…', force: true);
      final input = InputFileStream(src.path);
      final output = OutputFileStream(tarTmp.path);
      try {
        ArchiveService.gunzipDecodeStream(input, output);
      } finally {
        try { input.closeSync(); } catch (_) {}
        try { output.closeSync(); } catch (_) {}
      }
      t.send(0.28, 'Tar wrapper decoded', force: true);
    } else if (lower.endsWith('.tar.bz2') || lower.endsWith('.tbz2')) {
      if (total <= 256 * 1024 * 1024) {
        t.send(0.08, 'Reading tar.bz2…', force: true);
        final bytes = await src.readAsBytes();
        t.send(0.18, 'Applying BZ2 decoder…', force: true);
        final decoded = BZip2Decoder().decodeBytes(bytes);
        t.send(0.26, 'Writing temp tar…', force: true);
        if (decoded.isNotEmpty) tarTmp.writeAsBytesSync(decoded);
      } else {
        t.send(0.08, 'Reading large tar.bz2 (may be slow)…', force: true);
        final bytes = await src.readAsBytes();
        t.send(0.20, 'Applying BZ2 decoder…', force: true);
        final decoded = BZip2Decoder().decodeBytes(bytes);
        t.send(0.28, 'Writing temp tar…', force: true);
        if (decoded.isNotEmpty) tarTmp.writeAsBytesSync(decoded);
      }
    } else if (lower.endsWith('.tar.lz4') || lower.endsWith('.tlz4')) {
      if (total <= 384 * 1024 * 1024) {
        t.send(0.08, 'Reading tar.lz4…', force: true);
        final bytes = await src.readAsBytes();
        t.send(0.20, 'Applying LZ4 decoder…', force: true);
        final decoded = lz4FrameDecode(bytes);
        t.send(0.28, 'Writing temp tar…', force: true);
        if (decoded.isNotEmpty) tarTmp.writeAsBytesSync(decoded);
      } else {
        t.send(0.08, 'Reading large tar.lz4…', force: true);
        final bytes = await src.readAsBytes();
        t.send(0.20, 'Applying LZ4 decoder…', force: true);
        final decoded = lz4FrameDecode(bytes);
        t.send(0.28, 'Writing temp tar…', force: true);
        if (decoded.isNotEmpty) tarTmp.writeAsBytesSync(decoded);
      }
    } else if (lower.endsWith('.tar.zst') || lower.endsWith('.tzst')) {
      if (total <= 384 * 1024 * 1024) {
        t.send(0.08, 'Reading tar.zst…', force: true);
        final bytes = await src.readAsBytes();
        t.send(0.20, 'Applying ZSTD decoder…', force: true);
        final decoded = const ZstdDecoder().decodeBytes(bytes);
        t.send(0.28, 'Writing temp tar…', force: true);
        if (decoded.isNotEmpty) tarTmp.writeAsBytesSync(decoded);
      } else {
        t.send(0.08, 'Reading large tar.zst…', force: true);
        final bytes = await src.readAsBytes();
        t.send(0.20, 'Applying ZSTD decoder…', force: true);
        final decoded = const ZstdDecoder().decodeBytes(bytes);
        t.send(0.28, 'Writing temp tar…', force: true);
        if (decoded.isNotEmpty) tarTmp.writeAsBytesSync(decoded);
      }
    } else {
      // fallback: copy directly
      await src.copy(tarTmp.path);
    }

    return tarTmp.path;
  } catch (_) {
    try { if (tarTmp.existsSync()) tarTmp.deleteSync(); } catch (_) {}
    rethrow;
  }
}

/// Scan all source files/directories in one go before compression and calculate the total size
/// (used for subsequent byte-wise progress calculations).
_CompressionPlan _buildCompressionPlan(List<String> sourcePaths, _ProgressThrottler t) {
  final files = <_FileEntry>[];
  final emptyDirs = <String>[];
  int totalBytes = 0;

  for (int pi = 0; pi < sourcePaths.length; pi++) {
    final path = sourcePaths[pi];
    final type = FileSystemEntity.typeSync(path);
    if (type == FileSystemEntityType.file) {
      final f = File(path);
      final len = f.existsSync() ? f.lengthSync() : 0;
      files.add(_FileEntry(path, p.basename(path)));
      totalBytes += len;
    } else if (type == FileSystemEntityType.directory) {
      final dir = Directory(path);
      if (!dir.existsSync()) continue;
      final list = dir.listSync(recursive: true);
      bool hasFiles = false;
      for (final sub in list) {
        if (sub is File) {
          hasFiles = true;
          final relPath = p.relative(sub.path, from: p.dirname(path));
          final len = sub.existsSync() ? sub.lengthSync() : 0;
          files.add(_FileEntry(sub.path, relPath));
          totalBytes += len;
        } else if (sub is Directory) {
          final relDirPath = p.relative(sub.path, from: p.dirname(path));
          emptyDirs.add(relDirPath);
        }
      }
      if (!hasFiles && list.isEmpty) emptyDirs.add(p.basename(path));
    }
    final prog = 0.08 * ((pi + 1) / sourcePaths.length);
    t.send(prog, 'Scanning: ${p.basename(path)}');
  }
  return _CompressionPlan(files, emptyDirs, files.length, totalBytes);
}

class BackgroundOperation {
  final String id;
  final String title;
  final String archiveName;
  final bool isCompression;
  final String? destinationDir;
  /// The full path of the compressed package generated by the compression operation (used for
  /// highlighting after success)
  final String? destinationPath;
  double progress; // 0.0 to 1.0
  String currentFile;
  bool isRunningInBackground;
  // Speed tracking (bytes/second)
  double speedBytesPerSecond;
  // Number of bytes processed
  int bytesProcessed;
  // total bytes
  int totalBytes;
  // Number of bytes processed for the current file (inner progress ring)
  int currentFileBytes;
  // The total number of bytes of the current file (inner progress ring; 0 means unknown/not started)
  int currentFileTotal;
  // The number of files currently processed (1 base; 0 means unknown) + the total number of files in this operation (0 means unknown)
  int currentFileIndex;
  int totalFiles;

  /// In a restricted directory (pure Shizuku without root), the compression result needs to be
  /// uploaded through SAF: first written to a local temporary file, and then uploaded to the target
  /// directory via DocumentsContract by _onOperationComplete (the shell does not have write
  /// permission).
  final String? safLocalPath;
  final String? safParentDir;
  final String? safFileName;
  final bool safIsObb;

  BackgroundOperation({
    required this.id,
    required this.title,
    required this.archiveName,
    required this.isCompression,
    this.destinationDir,
    this.destinationPath,
    this.progress = 0.0,
    this.currentFile = '',
    this.isRunningInBackground = false,
    this.speedBytesPerSecond = 0.0,
    this.bytesProcessed = 0,
    this.totalBytes = 0,
    this.currentFileBytes = 0,
    this.currentFileTotal = 0,
    this.currentFileIndex = 0,
    this.totalFiles = 0,
    this.safLocalPath,
    this.safParentDir,
    this.safFileName,
    this.safIsObb = false,
  });
}

class _FileEntry {
  final String fullPath;
  final String relPath;
  _FileEntry(this.fullPath, this.relPath);
}

/// The final result of the compression/decompression operation. The caller (provider) decides the
/// subsequent action based on this: if the password fails, the window should pop up again to ask
/// for the password, instead of just saying "failed".
enum ArchiveOpResult {
  success,

  /// The user clicked "Cancel"/cancel from the notification.
  cancelled,

  /// The archive is encrypted but no password is provided.
  passwordRequired,

  /// Password provided but verification failed.
  passwordInvalid,

  /// Other failures (error prompts have been popped up by the service layer).
  failed,
}

class BackgroundArchiveService {
  static final BackgroundArchiveService instance = BackgroundArchiveService._();
  BackgroundArchiveService._() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'cancelOperationFromNotification') {
        cancelOperation();
      }
    });
  }

  static const _channel = MethodChannel('com.n1g31.z3nf113/notifications');

  final ValueNotifier<BackgroundOperation?> activeOperation = ValueNotifier(null);

  Isolate? _activeIsolate;
  ReceivePort? _receivePort;
  StreamSubscription? _portSubscription;
  VoidCallback? _onCompleteCallback;
  // speed tracking
  int? _lastSpeedTrackTime;
  int? _lastSpeedTrackBytes;

  /// The closing callback of the progress dialog box serves as a cover-up mechanism for
  /// ValueListenableBuilder
  void Function()? dialogCloseCallback;

  /// Directly stores the BuildContext of the dialog box, which is used to force close in
  /// _onOperationComplete
  BuildContext? _activeDialogContext;

  /// Dialog closing timer: force close the dialog box up to 5 seconds after the operation is
  /// completed
  Timer? _dialogCloseTimer;

  /// Stores the BuildContext of the dialog box, called by BackgroundOperationProgressDialog when
  /// showing
  void setActiveDialogContext(BuildContext context) {
    _activeDialogContext = context;
  }

  /// Force closing of the progress dialog box (multiple hedging mechanisms)
  void _forceCloseDialog() {
    final ctx = _activeDialogContext;
    _activeDialogContext = null;
    dialogCloseCallback = null;
    _dialogCloseTimer?.cancel();
    _dialogCloseTimer = null;

    if (ctx != null) {
      try {
        if (Navigator.canPop(ctx)) {
          Navigator.pop(ctx);
          return;
        }
      } catch (_) {}

      try {
        scheduleMicrotask(() {
          try {
            if (Navigator.canPop(ctx)) {
              Navigator.pop(ctx);
            }
          } catch (_) {}
        });
      } catch (_) {}
    }
  }

  /// Directly hold the provider reference to avoid refresh loss caused by incorrect onComplete
  /// callback capture timing.
  FileManagerProvider? _refreshProvider;
  BuildContext? _savedContext;

  /// The result slot for the current decompression operation (startExtraction return value); null
  /// for non-extraction operations.
  Completer<ArchiveOpResult>? _extractResult;

  /// Captured ScaffoldMessengerState: Saved early before showing bottom sheet / dialog
  ScaffoldMessengerState? _scaffoldMessenger;

  /// Clean up the temporary files "left by the killed isolate".
  ///
  /// Blocked compression (z3nf113_zip_*.tmp) and TAR.* decompression (z3nf113_extract_*.tar) will
  /// be loaded into the systemTemp as intermediate products, and will be deleted by finally after
  /// normal completion; however, when the user clicks "Cancel", the isolate will be killed
  /// directly, and finally will not be executed. ⇒ The residual files may be large. Only old files
  /// older than 1 hour are cleared here, and temporary files for running operations will never be
  /// touched.
  static void cleanupStaleTempFiles() {
    Future<void>(() async {
      try {
        final dir = Directory.systemTemp;
        if (!dir.existsSync()) return;
        final cutoff = DateTime.now().subtract(const Duration(hours: 1));
        await for (final e in dir.list(followLinks: false)) {
          if (e is! File) continue;
          final name = p.basename(e.path);
          if (!name.startsWith('z3nf113_zip_') &&
              !name.startsWith('z3nf113_extract_') &&
              !name.startsWith('z3nf113_compress_')) {
            continue;
          }
          try {
            if (e.statSync().modified.isBefore(cutoff)) e.deleteSync();
          } catch (_) {}
        }
      } catch (_) {}
    });
  }

  Future<void> startCompression({
    required BuildContext context,
    required List<String> sourcePaths,
    required String destinationPath,
    required String format,
    required int level,
    required bool deleteSource,
    String? targetRefreshDir,
    VoidCallback? onComplete,
    FileManagerProvider? provider,
    /// ZIP encrypted password (only valid in ZIP format; tar.* has no password concept and is
    /// ignored in non-ZIP formats).
    String? password,
    /// Volume size (MB): After the compression is completed, cut the finished product
    /// into.001/.002... volumes according to this size. If null or <= 0, the volume will not be
    /// divided. In file-by-file mode, each package is divided into separate volumes.
    int? splitSizeMB,
    /// File-by-file compression: Each source path generates an independent compressed package
    /// (basename.format, in the same directory), which is consistent with the separateArchives
    /// semantics of ArchiveService.createArchive.
    bool separateArchives = false,
    /// The actual writing disk path. Download temporary files from a restricted directory (pure
    /// Shizuku without root) and then upload them via SAF.
    String? writeDestinationPath,
    /// SAF Upload information: Temporary file after compression -> Target file name in restricted
    /// parent directory.
    String? safLocalPath,
    String? safParentDir,
    String? safFileName,
    bool safIsObb = false,
  }) async {
    final effectiveContext = context.mounted ? context : (navigatorKey.currentContext ?? context);
    final archiveName = p.basename(destinationPath);
    // Easily clean up the intermediate files left by the killed isolate (does not affect ongoing operations)
    cleanupStaleTempFiles();
    // File-by-file compression: expand each source path into an independent task (basename.format, same directory),
    // The semantics are consistent with ArchiveService.createArchive(separateArchives: true);
    // Single package mode has only one task. All tasks are executed serially within the same isolate, and progress is continuous across packages.
    final jobs = <Map<String, dynamic>>[];
    if (separateArchives) {
      for (final src in sourcePaths) {
        final name = p.basenameWithoutExtension(src);
        jobs.add({
          'sourcePaths': <String>[src],
          'destinationPath': _uniqueArchivePath(
              p.join(p.dirname(destinationPath), '$name.$format')),
        });
      }
    } else {
      jobs.add({
        'sourcePaths': sourcePaths,
        'destinationPath': writeDestinationPath ?? destinationPath,
      });
    }
    // The destinationPath (archiveName.format) passed in file-by-file mode will not actually exist.
    // Use the first finished package as the highlight target to complete the "open position" of the SnackBar.
    final resultPath =
        jobs.isNotEmpty ? jobs.first['destinationPath'] as String : destinationPath;
    final operation = BackgroundOperation(
      id: 'compress_${DateTime.now().millisecondsSinceEpoch}',
      title: L10n.of(effectiveContext).msg2f0138ad,
      archiveName: archiveName,
      isCompression: true,
      destinationDir: targetRefreshDir ?? p.dirname(destinationPath),
      destinationPath: resultPath,
      safLocalPath: safLocalPath,
      safParentDir: safParentDir,
      safFileName: safFileName,
      safIsObb: safIsObb,
    );

    activeOperation.value = operation;
    _scaffoldMessenger ??= ScaffoldMessenger.of(effectiveContext);
    _onCompleteCallback = onComplete;
    _refreshProvider = provider;
    _savedContext = effectiveContext;

    _dialogCloseTimer?.cancel();
    _dialogCloseTimer = null;

    BackgroundOperationProgressDialog.show(effectiveContext, this);

    _receivePort = ReceivePort();

    _activeIsolate = await Isolate.spawn(
      _compressIsolateTask,
      {
        'sendPort': _receivePort!.sendPort,
        'format': format,
        'level': level,
        'deleteSource': deleteSource,
        'password': password,
        'splitSizeMB': splitSizeMB,
        'jobs': jobs,
      },
    );

    _portSubscription = _receivePort!.listen((message) {
      if (message is Map<String, dynamic>) {
        final status = message['status'] as String;
        if (status == 'progress') {
          final progress = message['progress'] as double;
          final currentFile = message['currentFile'] as String;
          final bytesProcessed = message['bytesProcessed'] as int? ?? 0;
          final totalBytes = message['totalBytes'] as int? ?? 0;
          final currentFileBytes = message['currentFileBytes'] as int? ?? 0;
          final currentFileTotal = message['currentFileTotal'] as int? ?? 0;
          final currentIndex = message['currentIndex'] as int? ?? 0;
          final totalFiles = message['totalFiles'] as int? ?? 0;

          // Computation speed (bytes/second)
          final now = DateTime.now().millisecondsSinceEpoch;
          final elapsed = now - (_lastSpeedTrackTime ?? now);
          if (elapsed > 500 && bytesProcessed > 0) {
            final bytesDelta = bytesProcessed - (_lastSpeedTrackBytes ?? 0);
            operation.speedBytesPerSecond = (bytesDelta / (elapsed / 1000.0));
            _lastSpeedTrackTime = now;
            _lastSpeedTrackBytes = bytesProcessed;
          } else if (_lastSpeedTrackTime == null) {
            _lastSpeedTrackTime = now;
            _lastSpeedTrackBytes = bytesProcessed;
          }

          operation.progress = progress;
          operation.currentFile = currentFile;
          operation.bytesProcessed = bytesProcessed;
          operation.totalBytes = totalBytes;
          operation.currentFileBytes = currentFileBytes;
          operation.currentFileTotal = currentFileTotal;
          operation.currentFileIndex = currentIndex;
          operation.totalFiles = totalFiles;
          activeOperation.value = operation;
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          activeOperation.notifyListeners();

          if (operation.isRunningInBackground) {
            _updateNotification(operation);
          }
        } else if (status == 'completed') {
          _onOperationComplete(effectiveContext, operation, L10n.of(effectiveContext).msga2292820);
        } else if (status == 'error') {
          final error = message['error'] as String;
          _onOperationComplete(
              effectiveContext, operation, error, isError: true);
        }
      }
    });
  }

  /// Start decompression; the returned Future will be completed when the decompression actually
  /// ends (success/cancel/various failures), allowing the caller to pop up the window again to ask
  /// for the password when the "password error" occurs (real machine feedback: the password issue
  /// of the old implementation is completely silent, and the user thinks that the compressed
  /// package is damaged).
  Future<ArchiveOpResult> startExtraction({
    required BuildContext context,
    required String archivePath,
    required String destinationDir,
    String? password,
    FileManagerProvider? provider,
  }) async {
    final archiveName = p.basename(archivePath);
    // Easily clean up the intermediate files left by the killed isolate (does not affect ongoing operations)
    cleanupStaleTempFiles();
    final operation = BackgroundOperation(
      id: 'extract_${DateTime.now().millisecondsSinceEpoch}',
      title: L10n.of(context).msg0683ca6b,
      archiveName: archiveName,
      isCompression: false,
      destinationDir: destinationDir,
    );

    activeOperation.value = operation;
    _scaffoldMessenger ??= ScaffoldMessenger.of(context);
    // Record provider / context: Refresh the result directory in place after completion (the decompression product is immediately visible)
    _refreshProvider = provider;
    _savedContext = context;

    _dialogCloseTimer?.cancel();
    _dialogCloseTimer = null;

    // The result slot of this decompression (will be overwritten by the next decompression; the old Completer will no longer be waited for)
    final completer = _extractResult = Completer<ArchiveOpResult>();

    BackgroundOperationProgressDialog.show(context, this);

    _receivePort = ReceivePort();

    _activeIsolate = await Isolate.spawn(
      _extractIsolateTask,
      {
        'sendPort': _receivePort!.sendPort,
        'archivePath': archivePath,
        'destinationDir': destinationDir,
        'password': password,
      },
    );

    _portSubscription = _receivePort!.listen((message) {
      if (message is Map<String, dynamic>) {
        final status = message['status'] as String;
        if (status == 'progress') {
          final progress = message['progress'] as double;
          final currentFile = message['currentFile'] as String;
          final bytesProcessed = message['bytesProcessed'] as int? ?? 0;
          final totalBytes = message['totalBytes'] as int? ?? 0;
          final currentFileBytes = message['currentFileBytes'] as int? ?? 0;
          final currentFileTotal = message['currentFileTotal'] as int? ?? 0;
          final currentIndex = message['currentIndex'] as int? ?? 0;
          final totalFiles = message['totalFiles'] as int? ?? 0;

          // Computation speed (bytes/second)
          final now = DateTime.now().millisecondsSinceEpoch;
          final elapsed = now - (_lastSpeedTrackTime ?? now);
          if (elapsed > 500 && bytesProcessed > 0) {
            final bytesDelta = bytesProcessed - (_lastSpeedTrackBytes ?? 0);
            operation.speedBytesPerSecond = (bytesDelta / (elapsed / 1000.0));
            _lastSpeedTrackTime = now;
            _lastSpeedTrackBytes = bytesProcessed;
          } else if (_lastSpeedTrackTime == null) {
            _lastSpeedTrackTime = now;
            _lastSpeedTrackBytes = bytesProcessed;
          }

          operation.progress = progress;
          operation.currentFile = currentFile;
          operation.bytesProcessed = bytesProcessed;
          operation.totalBytes = totalBytes;
          operation.currentFileBytes = currentFileBytes;
          operation.currentFileTotal = currentFileTotal;
          operation.currentFileIndex = currentIndex;
          operation.totalFiles = totalFiles;
          activeOperation.value = operation;
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          activeOperation.notifyListeners();

          if (operation.isRunningInBackground) {
            _updateNotification(operation);
          }
        } else if (status == 'completed') {
          _onOperationComplete(
            context,
            operation,
            L10n.of(context).msg1f216eda,
            actualDestDir: message['destDir'] as String?,
            topLevelEntries: (message['topLevel'] as List?)?.cast<String>(),
          );
        } else if (status == 'error') {
          final error = message['error'] as String;
          final code = message['code'] as String? ?? 'other';
          // If the password fails, the "failure" prompt will not pop up (the information is meaningless to the user and will cover the retry dialog).
          // The caller pops up the "Enter Password" box again.
          final silent = code == 'password_required' || code == 'password_invalid';
          _onOperationComplete(effectiveContextOf(context), operation, error,
              isError: true, errorCode: code, silent: silent);
        }
      }
    });

    return completer.future;
  }

  /// In the message callback, the context may be unmounted (the dialog is recycled by the system).
  /// Here, the global navigatorKey / saved context is returned uniformly to ensure that prompts and
  /// refreshes can still be made.
  BuildContext effectiveContextOf(BuildContext context) {
    if (context.mounted) return context;
    return navigatorKey.currentContext ?? _savedContext ?? context;
  }

  void cancelOperation() {
    _dialogCloseTimer?.cancel();
    _dialogCloseTimer = null;
    _activeIsolate?.kill(priority: Isolate.beforeNextEvent);
    _activeIsolate = null;
    _portSubscription?.cancel();
    _portSubscription = null;
    _receivePort?.close();
    _receivePort = null;

    final operation = activeOperation.value;
    if (operation != null) {
      _cancelNotification(operation);
      activeOperation.value = null;
    }
    _forceCloseDialog();
    // User actively cancels: let the waiting party of startExtraction finish (otherwise Future will always hang)
    _finishPendingExtraction(ArchiveOpResult.cancelled);
  }

  void runInBackground() async {
    final operation = activeOperation.value;
    if (operation == null) return;

    final status = await Permission.notification.request();
    if (status.isGranted) {
      operation.isRunningInBackground = true;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      activeOperation.notifyListeners();
      _updateNotification(operation);
    } else {
      operation.isRunningInBackground = true;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      activeOperation.notifyListeners();
    }
  }

  Future<void> _updateNotification(BackgroundOperation operation) async {
    if (!Platform.isAndroid) return;
    try {
      final progressInt = (operation.progress * 100).toInt();
      // The notification action button text changes with the in-app language (there is no locale variant resource on the native side).
      final notifCtx = navigatorKey.currentContext;
      final notifL10n = notifCtx == null ? null : L10n.of(notifCtx);
      await _channel.invokeMethod('showProgressNotification', {
        'id': operation.id.hashCode,
        'title': operation.title,
        'message': '${operation.archiveName} ($progressInt%)',
        'progress': progressInt,
        'max': 100,
        'indeterminate': operation.progress <= 0.0,
        if (notifL10n != null) 'openLabel': notifL10n.ui_open,
        if (notifL10n != null) 'cancelLabel': notifL10n.ui_cancel,
      });
    } catch (e) {
      debugPrint('Error updating notification: $e');
    }
  }

  Future<void> _cancelNotification(BackgroundOperation operation) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('cancelNotification', {
        'id': operation.id.hashCode,
      });
    } catch (_) {}
  }

  void _onOperationComplete(BuildContext context, BackgroundOperation operation, String message,
      {bool isError = false,
      String errorCode = 'other',
      bool silent = false,
      String? actualDestDir,
      List<String>? topLevelEntries}) async {
    if (activeOperation.value == null) return;

    // Capture all needed context references before async gap
    final scaffoldMessenger = _scaffoldMessenger ?? ScaffoldMessenger.of(context);
    final isCompress = operation.isCompression;
    final destDir = operation.destinationDir;
    final destPath = operation.destinationPath;
    final archiveName = operation.archiveName;
    // The target directory of the "open location" and the items to be highlighted: decompress the real location returned by isolate,
    // If it cannot be obtained, it will return to the target directory recorded in the operation.
    final resultDir = isCompress ? destDir : (actualDestDir ?? destDir);
    final highlightPath = isCompress
        ? destPath
        : _extractHighlightPath(resultDir, topLevelEntries, archiveName, destDir);

    _activeIsolate = null;
    _portSubscription?.cancel();
    _portSubscription = null;
    _receivePort?.close();
    _receivePort = null;

    final onComplete = _onCompleteCallback;
    _onCompleteCallback = null;

    activeOperation.value = null;
    _forceCloseDialog();

    await Future.delayed(const Duration(milliseconds: 350));

    // Restricted directory (pure Shizuku without root) compression results: temporary files are deleted after being uploaded to the target directory via SAF.
    // shell(uid 2000) via FUSE No other application Android/{data,obb} write permission, DocumentsContract must be used.
    if (!isError &&
        operation.safLocalPath != null &&
        operation.safParentDir != null &&
        operation.safFileName != null) {
      try {
        final uploaded = await SafAndroidDataService.uploadFileViaSaf(
          operation.safLocalPath!,
          operation.safParentDir!,
          operation.safFileName!,
          isObb: operation.safIsObb,
        );
        if (uploaded) {
          try {
            await File(operation.safLocalPath!).delete();
          } catch (_) {}
        } else {
          debugPrint('[Z3nF113][Archive] SAF upload failed for ${operation.safLocalPath}');
        }
      } catch (e) {
        debugPrint('[Z3nF113][Archive] SAF upload error: $e');
      }
    }

    if (operation.isRunningInBackground) {
      if (Platform.isAndroid) {
        final id = operation.id.hashCode;
        await _channel.invokeMethod('showProgressNotification', {
          'id': id,
          'title': isError ? 'Operation failed' : 'Success',
          'message': isError ? 'Compression/extraction failed.' : '${operation.archiveName} processed successfully.',
          'progress': 100,
          'max': 100,
          'indeterminate': false,
        });
        Future.delayed(const Duration(seconds: 5), () {
          _channel.invokeMethod('cancelNotification', {'id': id});
        });
      }
    }

    // Failure prompt. The old implementation of the isError branch displays nothing (the message parameter is not used at all),
    // What the user sees is "the progress bar disappears and there is nothing" ⇒ It is thought that the compressed package is damaged/the operation is successful but the file is empty.
    // Password errors remain silent, and the caller pops up the "Enter Password" box again (to avoid a fight between the two prompts).
    if (isError && !silent && context.mounted) {
      final l10n = L10n.of(context);
      final title = isCompress
          ? l10n.msg_archive_compress_failed
          : l10n.msg_archive_extract_failed;
      final detail = errorCode == 'content_unavailable'
          ? l10n.msg_archive_content_unavailable
          : message;
      scaffoldMessenger.showSnackBar(
        SnackBar(
          content: Text('$title\n$detail'),
          backgroundColor: Colors.red.shade700,
          duration: const Duration(seconds: 6),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }

    if (!isError && resultDir != null && context.mounted) {
      final l10n = L10n.of(context);
      final msg = isCompress ? l10n.msg_compress_open_location : l10n.msgc18fb099;
      final openDir = isCompress
          ? (destPath != null ? p.dirname(destPath) : resultDir)
          : resultDir;
      final targetPath = highlightPath;
      // The trigger page may be hung on the Navigator (category page/toolbox, etc.) in the shell. Use its
      // context collapses the upper page and then returns to the underlying navigator.
      final triggerContext =
          (_savedContext != null && _savedContext!.mounted) ? _savedContext : null;
      scaffoldMessenger.showSnackBar(
        SnackBar(
          content: Row(
            children: [
              Expanded(child: Text(msg)),
              TextButton(
                onPressed: () async {
                  scaffoldMessenger.hideCurrentSnackBar();
                  try {
                    final navContext = navigatorKey.currentContext;
                    if (navContext == null) {
                      debugPrint('[Z3nF113][Archive] OK: navigatorKey.currentContext is null');
                      return;
                    }
                    final provider = Provider.of<FileManagerProvider>(navContext, listen: false);
                    // 1) First collapse the upper-level pages (compressed package viewer/category sub-page/recent page) and get feedback immediately.
                    try {
                      if (triggerContext != null && triggerContext.mounted) {
                        Navigator.of(triggerContext).popUntil((route) => route.isFirst);
                      }
                    } catch (e) {
                      debugPrint('[Z3nF113][Archive] OK: popUntil failed in shell $e');
                    }
                    navigatorKey.currentState?.popUntil((route) => route.isFirst);
                    // 2) Then write the target directory into the browse tab and highlight it. Go with the existing
                    // "Open location" link (await load → set highlight → notify):
                    // The highlight must fall on the loaded list, otherwise there is no target item in the list.
                    // It is neither highlighted nor scrolled - all the user sees is "click OK but no response".
                    // ⚠️ Do not change back to "pending directory → notifier → microtask →
                    // postFrame" three-level asynchronous chain: any link is preemptively reset notifier, pending
                    // It is silently discarded (see openFile for similar instructions).
                    if (targetPath != null) {
                      try {
                        await provider.showFileInLocation(targetPath);
                      } catch (e) {
                        debugPrint('[Z3nF113][Archive] OK: Failed to locate $targetPath $e');
                      }
                    } else {
                      try {
                        await provider.loadDirectory(openDir);
                      } catch (e) {
                        debugPrint('[Z3nF113][Archive] OK: Loading $openDir failed $e');
                      }
                    }
                    debugPrint('[Z3nF113][Archive] OK: openDir=$openDir target=$targetPath');
                    // 3) Finally, switch to the Browse tab (clear out any remaining directories to be navigated to avoid the home page)
                    // consumption to the last target).
                    provider.clearPendingBrowseNavigation();
                    provider.setNavigateToBrowseTab(true);
                  } catch (e) {
                    debugPrint('[Z3nF113][Archive] OK: Navigation exception $e');
                  }
                },
                child: Text(l10n.ui_confirm, style: const TextStyle(color: Colors.white)),
              ),
              TextButton(
                onPressed: () {
                  scaffoldMessenger.hideCurrentSnackBar();
                },
                child: Text(l10n.ui_cancel, style: const TextStyle(color: Colors.white70)),
              ),
            ],
          ),
          backgroundColor: Colors.green,
          duration: const Duration(seconds: 8),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }

    // After completion, the "result directory" is automatically refreshed: the compressed package/decompressed product immediately appears in the list.
    // Users no longer need to manually pull down to refresh (in the old implementation, only compression will be refreshed. To decompress, you must click on the dialog.
    // "OK → Open location" will refresh).
    // Only refresh the directory where the user is currently staying: the decompression target may be another directory (or the user has switched to another directory)
    // page/tab), unconditional loadDirectory(destDir) will drag the user away from the current location.
    if (!isError && destDir != null) {
      FileManagerProvider? provider = _refreshProvider;
      if (provider == null && _savedContext != null) {
        try {
          provider =
              Provider.of<FileManagerProvider>(_savedContext!, listen: false);
        } catch (e) {
          debugPrint('Error resolving provider for refresh: $e');
        }
      }
      if (provider != null) {
        if (provider.currentPath == destDir) {
          try {
            await provider.loadDirectory(destDir,
                showLoading: false, clearCache: true);
          } catch (e) {
            debugPrint('Error refreshing via provider: $e');
          }
        }
      } else if (onComplete != null) {
        try {
          await Future.delayed(Duration.zero, () {
            try {
              onComplete();
            } catch (_) {}
          });
        } catch (_) {}
      }
    }

    _finishPendingExtraction(
        isError ? _resultForErrorCode(errorCode) : ArchiveOpResult.success);
  }

  /// The item to be highlighted in "Open Location" after decompression is complete.
  ///
  /// Prioritize the real top-level entry returned by isolate: when a subfolder is automatically
  /// created, it is the first item in the folder, and when the compressed package has only one
  /// top-level folder (the content is directly extracted to the target directory), it is that
  /// folder. The old implementation always uses "target directory + compressed package name". In
  /// the latter case, the path does not exist, and there seems to be no response when clicking
  /// "OK".
  String? _extractHighlightPath(String? resultDir, List<String>? topLevelEntries,
      String archiveName, String? destDir) {
    if (resultDir == null) return null;
    if (topLevelEntries != null && topLevelEntries.isNotEmpty) {
      return p.join(resultDir, topLevelEntries.first);
    }
    if (destDir != null && resultDir != destDir) return null;
    return p.join(resultDir, p.basenameWithoutExtension(archiveName));
  }

  /// Map failure codes to caller semantics.
  ArchiveOpResult _resultForErrorCode(String code) {
    switch (code) {
      case 'password_required':
        return ArchiveOpResult.passwordRequired;
      case 'password_invalid':
        return ArchiveOpResult.passwordInvalid;
      default:
        return ArchiveOpResult.failed;
    }
  }

  void _finishPendingExtraction(ArchiveOpResult result) {
    final completer = _extractResult;
    _extractResult = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete(result);
    }
  }

  /// Add a file to ZIP by "deflate block by block + report progress block by block".
  ///
  /// Background: `ZipEncoder.addFile` of package:archive 3.6.1 will first read
  /// `content.toUint8List()` the entire entry and then `Deflate(...).getBytes()` synchronously
  /// compress the items to be compressed, without any callback in the middle - so the progress bar
  /// remains motionless during "compressing a large file", and the user thinks it is stuck.
  ///
  /// Here, we deflate the chunks into temporary files, and then pass the "compressed data" to
  /// ZipEncoder for transparent transmission (rawContent + DEFLATE + crc32): the output is exactly
  /// the same as the native path (central directory, WinZip-AES encryption is still generated by
  /// the encoder), but 1) the real byte progress can be reported after each block (outer circle +
  /// inner circle); 2) There is no need to read the entire file into memory (the native path is
  /// full read + deflate output double).
  ///
  /// Returning false indicates that this item has not been added (the caller falls back to
  /// `enc.addFile`), ensuring that any exception will not cause compression to fail. Empty files
  /// also return false (take the native path, the cost is negligible).
  static bool _addZipEntryWithProgress({
    required ZipFileEncoder enc,
    required File src,
    required String entryPath,
    required int fileSize,
    required int? level,
    required _ProgressThrottler t,
    required int processedBytesBefore,
    required int totalBytes,
    required int index,
    required int totalFiles,
  }) {
    if (fileSize <= 0) return false;

    File? tmp;
    RandomAccessFile? raf;
    OutputFileStream? out;
    try {
      tmp = File(p.join(Directory.systemTemp.path,
          'z3nf113_zip_${DateTime.now().microsecondsSinceEpoch}_$index.tmp'));
      out = OutputFileStream(tmp.path);
      raf = src.openSync();

      final buf = Uint8List(_kChunkSize);
      Deflate? defl;
      int crc32 = 0;
      int processed = 0;

      while (true) {
        final n = raf.readIntoSync(buf, 0, buf.length);
        if (n <= 0) break;
        // Use InputStream to wrap this block, and check after reading isEOS: deflate has not been vacated in the window
        // It may return early when space is available (zlib's need_more), and residual data must continue to be fed to it.
        // Otherwise, bytes will be lost silently ⇒ The compressed package will be damaged. Make sure you have eaten thoroughly before continuing to the next section.
        final inStream =
            n == buf.length ? InputStream(buf) : InputStream(buf, length: n);
        if (defl == null) {
          defl = Deflate.buffer(inStream,
              level: level, flush: Deflate.NO_FLUSH, output: out);
        } else {
          defl.addBuffer(inStream, flush: Deflate.NO_FLUSH);
        }
        if (!inStream.isEOS) {
          // In extreme cases, the whole block cannot be eaten: the block path is abandoned and the caller falls back to
          // The native single file path of the archive package ensures that the correctness of the output is given priority.
          debugPrint('[Z3nF113][Archive] deflate The complete block is not consumed, fallback to the native path');
          return false;
        }
        crc32 = getCrc32(n == buf.length ? buf : buf.sublist(0, n), crc32);
        processed += n;
        final denom = totalBytes <= 0 ? 1 : totalBytes;
        t.send(
          (0.10 + ((processedBytesBefore + processed) / denom) * 0.80)
              .clamp(0.0, 0.90),
          entryPath,
          bytesProcessed: processedBytesBefore + processed,
          totalBytes: totalBytes,
          currentFileBytes: processed,
          currentFileTotal: fileSize,
          currentIndex: index,
          totalFiles: totalFiles,
        );
      }

      if (defl == null) return false; // Unable to read content (file disappears, etc.): leave it to the native path
      defl.addBytes(const <int>[], flush: Deflate.FINISH);
      defl.finish();
      out.closeSync();
      out = null;
      raf.closeSync();
      raf = null;

      // Use "compressed data" to construct entries: ZipEncoder will use the rawContent transparent transmission branch.
      // The compression is no longer repeated; crc32 is calculated by us in chunks to prevent it from reading the whole thing again.
      final afOut = ArchiveFile(
          entryPath, fileSize, InputFileStream(tmp.path), ArchiveFile.DEFLATE);
      afOut.crc32 = crc32;
      afOut.lastModTime =
          src.lastModifiedSync().millisecondsSinceEpoch ~/ 1000;
      afOut.mode = src.statSync().mode;
      enc.addArchiveFile(afOut); // Internal autoClose: Close the InputFileStream
      return true;
    } catch (e) {
      debugPrint('[Z3nF113][Archive] Chunked compression fallback native path: $e');
      return false;
    } finally {
      try { raf?.closeSync(); } catch (_) {}
      try { out?.closeSync(); } catch (_) {}
      try {
        if (tmp != null && tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
    }
  }

/// Compression isolate entry: Execute all jobs serially (multiple in file-by-file mode, one in
/// single-package mode), and report completed only after all are completed. The progress is
/// calculated in segments according to the number of jobs and is continuous across packages.
static void _compressIsolateTask(Map<String, dynamic> args) async {
    final sendPort = args['sendPort'] as SendPort;
    final format = args['format'] as String;
    final level = args['level'] as int;
    final deleteSource = args['deleteSource'] as bool;
    final password = args['password'] as String?;
    final splitSizeMB = args['splitSizeMB'] as int?;
    final jobs = (args['jobs'] as List<dynamic>)
        .map((e) => e as Map<String, dynamic>)
        .toList();
    final t = _ProgressThrottler(sendPort);

    if (jobs.isEmpty) {
      sendPort.send({'status': 'error', 'error': 'No files to compress'});
      return;
    }

    try {
      for (int j = 0; j < jobs.length; j++) {
        final job = jobs[j];
        final base = j / jobs.length;
        final span = 1.0 / jobs.length;
        if (jobs.length > 1) {
          // Multi-package mode: The current package name is forced to be refreshed at the beginning of each package, allowing users to see the progress of each package.
          t.send(base + 0.001, p.basename(job['destinationPath'] as String),
              force: true);
        }
        await _compressOneJob(
          sourcePaths: (job['sourcePaths'] as List<dynamic>).cast<String>(),
          destinationPath: job['destinationPath'] as String,
          format: format,
          level: level,
          deleteSource: deleteSource,
          password: password,
          splitSizeMB: splitSizeMB,
          sendPort: sendPort,
          progBase: base,
          progSpan: span,
        );
      }
      t.send(1.0, 'Archive created successfully', force: true);
      await Future.delayed(const Duration(milliseconds: 200));
      sendPort.send({'status': 'completed'});
    } catch (e, stackTrace) {
      final msg = 'Compression failed: ${e.toString()}';
      debugPrint('$msg\n$stackTrace');
      sendPort.send({'status': 'error', 'error': msg});
    }
  }

  /// The complete process of a single compression task: Scan → Encode → Volume Cut → Delete source
  /// files. [progBase]/[progSpan] Convert the progress of this task [0,1] to the corresponding
  /// interval of the total progress, so that the total progress bar advances continuously during
  /// file-by-file compression (multiple jobs); for single package, the default 0/1 does not shift.
  static Future<void> _compressOneJob({
    required List<String> sourcePaths,
    required String destinationPath,
    required String format,
    required int level,
    required bool deleteSource,
    required String? password,
    required int? splitSizeMB,
    required SendPort sendPort,
    double progBase = 0.0,
    double progSpan = 1.0,
  }) async {
    final t =
        _ProgressThrottler(sendPort, progBase: progBase, progSpan: progSpan);

    t.send(0.0, 'Scanning files...', force: true);

    // ----Phase 1: Scan and build plan (within 8%)----
    final plan = _buildCompressionPlan(sourcePaths, t);
    if (plan.files.isEmpty && plan.emptyDirs.isEmpty) {
      throw Exception('No files to compress');
    }
    final normDest = destinationPath.toLowerCase();
    plan.files.removeWhere((e) => e.fullPath.toLowerCase() == normDest);

    final int totalBytes = plan.totalByteCount <= 0 ? 1 : plan.totalByteCount;
    int processedBytes = 0;

    // Scan ends: The total number of bytes is known at this time. Bring the bytes and the dialog will immediately display "0 B / total amount".
    // Instead of hanging at 0 B / 0 B (it looks like it didn't start).
    t.send(0.09, 'Starting compression…', force: true,
        bytesProcessed: 0, totalBytes: totalBytes);
    await Future<void>.delayed(Duration.zero);

    // ---- Phase 2: Select the compression path according to the format ----
    // ZIP: Entry-by-entry "block deflate to temporary file → hand over to ZipFileEncoder for transparent transmission"
    // (_addZipEntryWithProgress). package:archive 3.6.1 of ZipFileEncoder.addFile
    // For each entry, the entire content + one-time synchronization deflate will be read, without any callback during this period: large files
    // When compressing, the progress bar will stop from beginning to end (feedback from the real machine "I thought it was stuck"/"0 B / 0 B"),
    // The peak memory is also a double copy of "whole file + compression result". After changing to block, the real progress can be reported block by block.
    // It is no longer necessary to enter the entire file into the memory; when a password is provided, ZipEncoder still performs WinZip-AES encryption item by item.
    // The password is converted to UTF-8 byte string by zipEncodePassword, and the ArchiveService encoding path and
    // The candidate decryption logic of decodeZip remains symmetrical (third-party tools can also decrypt it normally).
    if (format == 'zip') {
      final pw = password;
      final enc = ZipFileEncoder(
        password: (pw != null && pw.isNotEmpty)
            ? ArchiveService.zipEncodePassword(pw)
            : null,
      );
      enc.create(destinationPath, level: level);
      int compressedBytes = 0;
      try {
        for (int i = 0; i < plan.files.length; i++) {
          final entry = plan.files[i];
          final src = File(entry.fullPath);
          if (!src.existsSync()) continue;
          final fileSize = src.lengthSync();
          // Switch to the current file: report 0 bytes first, and let the "current file" and the inner circle follow immediately
          t.send(0.10 + (compressedBytes / totalBytes) * 0.80, entry.relPath,
              bytesProcessed: compressedBytes,
              totalBytes: totalBytes,
              currentFileBytes: 0,
              currentFileTotal: fileSize,
              currentIndex: i + 1,
              totalFiles: plan.files.length);
          // Block deflate + report the real progress block by block; if it fails, fall back to the native single file path of the archive package
          // (The native path is read and compressed in its entirety, and there is no progress during this period. It is only used as a guide).
          final ok = _addZipEntryWithProgress(
            enc: enc,
            src: src,
            entryPath: entry.relPath,
            fileSize: fileSize,
            level: level,
            t: t,
            processedBytesBefore: compressedBytes,
            totalBytes: totalBytes,
            index: i + 1,
            totalFiles: plan.files.length,
          );
          if (!ok) {
            await enc.addFile(src, entry.relPath);
          }
          compressedBytes += fileSize;
          // Fix: Previously, the prog here was calculated "before the start of this file", causing the progress of the entire package to take forever.
          // One file behind (the last frame does not move when there are multiple files). Now recalculate based on the accumulated bytes.
          t.send(
              (0.10 + (compressedBytes / totalBytes) * 0.80).clamp(0.0, 0.90),
              entry.relPath,
              bytesProcessed: compressedBytes,
              totalBytes: totalBytes,
              currentFileBytes: fileSize,
              currentFileTotal: fileSize,
              currentIndex: i + 1,
              totalFiles: plan.files.length);
          // Give up the event loop: progress messages can be processed in time after reaching the main isolate via SendPort
          await Future<void>.delayed(Duration.zero);
        }
        for (final d in plan.emptyDirs) {
          final normalized = d.endsWith('/') ? d : '$d/';
          final af = ArchiveFile(normalized, 0, null);
          af.isFile = false;
          enc.addArchiveFile(af);
        }
        // The encrypted package needs to be done again AES at the end of the encoder (the entire package is synchronized, and the progress cannot be subdivided).
        // It is clearly stated in the copy to prevent users from thinking that it is stuck at 95%.
        t.send(0.95, (pw != null && pw.isNotEmpty) ? 'Encrypting…' : 'Finalizing…',
            force: true,
            bytesProcessed: compressedBytes, totalBytes: totalBytes);
        await enc.close();
      } catch (e) {
        try { enc.closeSync(); } catch (_) {}
        rethrow;
      }
    } else if (format == 'tar') {
      // TarEncoder.add → TarFile.write → output.writeInputStream(InputStreamBase) is true streaming,
      // It will not wrap up toUint8List, you can continue to use it.
      final output = OutputFileStream(destinationPath);
      final enc = TarEncoder();
      enc.start(output);
      for (int i = 0; i < plan.files.length; i++) {
        final entry = plan.files[i];
        final src = File(entry.fullPath);
        if (!src.existsSync()) continue;
        final size = src.lengthSync();
        t.send(0.10 + (processedBytes / totalBytes) * 0.88, entry.relPath,
            currentFileBytes: 0, currentFileTotal: size,
            currentIndex: i + 1, totalFiles: plan.files.length);
        final fileStream = InputFileStream(src.path);
        final af = ArchiveFile.stream(entry.relPath, size, fileStream);
        af.lastModTime = src.lastModifiedSync().millisecondsSinceEpoch ~/ 1000;
        af.mode = src.statSync().mode;
        enc.add(af);
        fileStream.closeSync();
        processedBytes += size;
        t.send(0.10 + (processedBytes / totalBytes) * 0.88, entry.relPath,
            currentFileBytes: size, currentFileTotal: size,
            currentIndex: i + 1, totalFiles: plan.files.length);
        await Future<void>.delayed(Duration.zero);
      }
      for (final d in plan.emptyDirs) {
        final normalized = d.endsWith('/') ? d : '$d/';
        final af = ArchiveFile(normalized, 0, null);
        af.isFile = false;
        enc.add(af);
      }
      enc.finish();
      output.closeSync();
    } else {
      // tar.gz / tar.bz2 / tar.lz4 / tar.zst: First generate a TAR temporary file, and then stream the outer layer.
      // TAR Temporary files: TarEncoder is true streaming; tar.gz uses GZipEncoder (Deflate.buffer).
      final tmpDir = Directory.systemTemp;
      final tarTmp = File(p.join(tmpDir.path, 'z3nf113_compress_${DateTime.now().millisecondsSinceEpoch}.tar'));
      try {
        // Step 2a: Streaming writing TAR (0.10 → 0.55 is advanced by bytes)
        final output = OutputFileStream(tarTmp.path);
        final enc = TarEncoder();
        enc.start(output);
        for (int i = 0; i < plan.files.length; i++) {
          final entry = plan.files[i];
          final src = File(entry.fullPath);
          if (!src.existsSync()) continue;
          final size = src.lengthSync();
          t.send(0.10 + (processedBytes / totalBytes) * 0.45, entry.relPath,
              currentFileBytes: 0, currentFileTotal: size,
              currentIndex: i + 1, totalFiles: plan.files.length);
          final fileStream = InputFileStream(src.path);
          final af = ArchiveFile.stream(entry.relPath, size, fileStream);
          af.lastModTime = src.lastModifiedSync().millisecondsSinceEpoch ~/ 1000;
          af.mode = src.statSync().mode;
          enc.add(af);
          fileStream.closeSync();
          processedBytes += size;
          t.send(0.10 + (processedBytes / totalBytes) * 0.45, entry.relPath,
              currentFileBytes: size, currentFileTotal: size,
              currentIndex: i + 1, totalFiles: plan.files.length);
          await Future<void>.delayed(Duration.zero);
        }
        for (final d in plan.emptyDirs) {
          final normalized = d.endsWith('/') ? d : '$d/';
          final af = ArchiveFile(normalized, 0, null);
          af.isFile = false;
          enc.add(af);
        }
        enc.finish();
        output.closeSync();

        // Step 2b: Stream encode TAR to the target compression format (byte advancement 0.55 → 0.98)
        t.send(0.56, 'Encoding $format archive…', force: true);
        await _encodeTarToCompressedFormat(tarTmp, destinationPath, format, level, t);
      } finally {
        if (tarTmp.existsSync()) {
          try { tarTmp.deleteSync(); } catch (_) {}
        }
      }
    }

    t.send(0.985, 'Finalizing…', force: true);

    // ----Phase 2.5: Roll cutting (if necessary)----
    // Same strategy as ArchiveService._splitArchiveIntoParts: chunk IO according to chunkSize,
    // Do not read the entire compressed package into RAM; output dest.001 / dest.002..., and delete the entire package that is not divided into volumes.
    // In file-by-file mode, each job is divided into volumes independently.
    if (splitSizeMB != null && splitSizeMB > 0) {
      final chunkSize = splitSizeMB * 1024 * 1024;
      final srcFile = File(destinationPath);
      if (srcFile.existsSync()) {
        final total = srcFile.lengthSync();
        if (total > chunkSize) {
          _splitFileIntoParts(srcFile, destinationPath, chunkSize);
          srcFile.deleteSync();
        }
      }
    }

    // ---- Phase 3: Delete source files ----
    if (deleteSource) {
      for (final path in sourcePaths) {
        try {
          final type = FileSystemEntity.typeSync(path);
          if (type == FileSystemEntityType.directory) {
            Directory(path).deleteSync(recursive: true);
          } else if (type == FileSystemEntityType.file) {
            File(path).deleteSync();
          }
        } catch (_) {}
      }
    }
  }

  /// Cut the generated compressed package into.001/.002... into volumes according to chunkSize
  /// (blocked IO, not reading the entire package into memory). Behavior consistent with
  /// ArchiveService._splitArchiveIntoParts: the caller is responsible for deleting the original
  /// entire package.
  static void _splitFileIntoParts(File srcFile, String destBase, int chunkSize) {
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
        } finally {
          partRaf.closeSync();
        }
        remaining -= read;
        partNum++;
      }
    } finally {
      raf.closeSync();
    }
  }

  /// Generate a non-conflicting compressed package path: when the target already exists, increment
  /// by name(1).ext / name(2).ext, consistent with the automatic renaming behavior of ordinary
  /// single package paths, and avoid silent overwriting of existing files in file-by-file mode.
  static String _uniqueArchivePath(String dest) {
    if (!File(dest).existsSync()) return dest;
    final dir = p.dirname(dest);
    final base = p.basenameWithoutExtension(dest);
    final ext = p.extension(dest);
    int counter = 1;
    String candidate;
    do {
      candidate = p.join(dir, '$base($counter)$ext');
      counter++;
    } while (File(candidate).existsSync());
    return candidate;
  }

  /// Encode the generated TAR file into the corresponding compression format according to the
  /// format, read and write in a streaming manner, and do not read the entire package into the
  /// memory at once.
  static Future<void> _encodeTarToCompressedFormat(
      File tarFile, String destinationPath, String format, int level, _ProgressThrottler t) async {
    final int total = tarFile.lengthSync();
    if (total <= 0) {
      tarFile.copySync(destinationPath);
      return;
    }

    try {
      int processed = 0;

      if (format == 'tar.gz') {
        // tar.gz: GZipEncoder streaming InputFileStream -> OutputFileStream
        final input = InputFileStream(tarFile.path);
        final outStream = OutputFileStream(destinationPath);
        try {
          GZipEncoder().encode(input, level: level, output: outStream);
        } finally {
          try { input.closeSync(); } catch (_) {}
          try { outStream.closeSync(); } catch (_) {}
        }
        t.send(0.98, 'tar.gz encoded', force: true);
      } else if (format == 'tar.bz2') {
        final output = File(destinationPath)..createSync(recursive: true);
        final sink = output.openWrite();
        try {
          if (total > 1024 * 1024 * 1024) {
            // If it is too large, it will be directly downgraded to copy tar.
            final raf = tarFile.openSync();
            try {
              final buf = Uint8List(_kChunkSize);
              while (true) {
                final read = raf.readIntoSync(buf);
                if (read <= 0) break;
                processed += read;
                if (read == _kChunkSize) {
                  sink.add(buf);
                } else {
                  sink.add(Uint8List.fromList(buf.sublist(0, read)));
                }
                t.send(0.56 + (processed / total) * 0.4, 'Copying tar (too large for bz2)…');
                await Future<void>.delayed(Duration.zero);
              }
            } finally { raf.closeSync(); }
          } else {
            final bytesBuilder = BytesBuilder(copy: false);
            final raf = tarFile.openSync();
            try {
              final buf = Uint8List(_kChunkSize);
              while (true) {
                final read = raf.readIntoSync(buf);
                if (read <= 0) break;
                processed += read;
                if (read == _kChunkSize) {
                  bytesBuilder.add(buf);
                } else {
                  bytesBuilder.add(Uint8List.fromList(buf.sublist(0, read)));
                }
                t.send(0.56 + (processed / total) * 0.4, 'Reading tar…');
              }
            } finally { raf.closeSync(); }
            t.send(0.96, 'Applying BZ2…', force: true);
            final raw = bytesBuilder.takeBytes();
            final encoded = BZip2Encoder().encode(raw);
            if (encoded.isNotEmpty) sink.add(encoded);
          }
          await sink.flush();
          await sink.close();
        } catch (_) {
          try { await sink.close(); } catch (_) {}
          rethrow;
        }
      } else if (format == 'tar.lz4') {
        final output = File(destinationPath)..createSync(recursive: true);
        final sink = output.openWrite();
        try {
          if (total > 512 * 1024 * 1024) {
            final raf = tarFile.openSync();
            try {
              final buf = Uint8List(_kChunkSize);
              while (true) {
                final read = raf.readIntoSync(buf);
                if (read <= 0) break;
                processed += read;
                if (read == _kChunkSize) {
                  sink.add(buf);
                } else {
                  sink.add(Uint8List.fromList(buf.sublist(0, read)));
                }
                t.send(0.56 + (processed / total) * 0.4, 'Copying tar (too large for lz4)…');
                await Future<void>.delayed(Duration.zero);
              }
            } finally { raf.closeSync(); }
          } else {
            final bb = BytesBuilder(copy: false);
            final raf = tarFile.openSync();
            try {
              final buf = Uint8List(_kChunkSize);
              while (true) {
                final read = raf.readIntoSync(buf);
                if (read <= 0) break;
                processed += read;
                bb.add(read == _kChunkSize ? buf : Uint8List.fromList(buf.sublist(0, read)));
                t.send(0.56 + (processed / total) * 0.4, 'Reading tar…');
              }
            } finally { raf.closeSync(); }
            t.send(0.96, 'Applying LZ4…', force: true);
            final raw = bb.takeBytes();
            final encoded = lz4FrameEncode(raw);
            if (encoded.isNotEmpty) sink.add(encoded);
          }
          await sink.flush();
          await sink.close();
        } catch (_) {
          try { await sink.close(); } catch (_) {}
          rethrow;
        }
      } else if (format == 'tar.zst') {
        final output = File(destinationPath)..createSync(recursive: true);
        final sink = output.openWrite();
        try {
          if (total > 512 * 1024 * 1024) {
            final raf = tarFile.openSync();
            try {
              final buf = Uint8List(_kChunkSize);
              while (true) {
                final read = raf.readIntoSync(buf);
                if (read <= 0) break;
                processed += read;
                if (read == _kChunkSize) {
                  sink.add(buf);
                } else {
                  sink.add(Uint8List.fromList(buf.sublist(0, read)));
                }
                t.send(0.56 + (processed / total) * 0.4, 'Copying tar (too large for zst)…');
                await Future<void>.delayed(Duration.zero);
              }
            } finally { raf.closeSync(); }
          } else {
            final bb = BytesBuilder(copy: false);
            final raf = tarFile.openSync();
            try {
              final buf = Uint8List(_kChunkSize);
              while (true) {
                final read = raf.readIntoSync(buf);
                if (read <= 0) break;
                processed += read;
                bb.add(read == _kChunkSize ? buf : Uint8List.fromList(buf.sublist(0, read)));
                t.send(0.56 + (processed / total) * 0.4, 'Reading tar…');
              }
            } finally { raf.closeSync(); }
            t.send(0.96, 'Applying ZSTD…', force: true);
            final raw = bb.takeBytes();
            final encoded = const ZstdEncoder().encodeBytes(raw);
            if (encoded.isNotEmpty) sink.add(encoded);
          }
          await sink.flush();
          await sink.close();
        } catch (_) {
          try { await sink.close(); } catch (_) {}
          rethrow;
        }
      } else {
        // Unknown format: copy TAR
        await tarFile.copy(destinationPath);
      }
    } catch (_) {
      rethrow;
    }
  }

  /// Fix non-UTF-8 encoded file names in ZIP files (such as GBK encoded Chinese file names)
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
      final decoded = gbk.decode(bytes);
      return decoded;
    } catch (_) {
      return name;
    }
  }

  static void _extractIsolateTask(Map<String, dynamic> args) async {
    final sendPort = args['sendPort'] as SendPort;
    final archivePath = args['archivePath'] as String;
    final destinationDir = args['destinationDir'] as String;
    final password = args['password'] as String?;
    final t = _ProgressThrottler(sendPort);

    String? tempTarPath;

    // The actual drop point and top-level entry used for "Open Location": when automatically creating a subfolder, the drop point ≠ destinationDir;
    // When the compressed package has only one top-level folder, the content is directly extracted to the target directory, and the path is guessed based on the compressed package name.
    // does not exist (old implementation points "OK" as if nothing happened).
    var actualDestDir = destinationDir;
    final topLevelEntries = <String>{};
    void sendCompleted() => sendPort.send({
          'status': 'completed',
          'destDir': actualDestDir,
          'topLevel': topLevelEntries.toList(),
        });

    try {
      t.send(0.0, 'Reading archive…', force: true);
      final file = File(archivePath);
      if (!file.existsSync()) {
        sendPort.send({'status': 'error', 'error': 'Archive file not found'});
        return;
      }
      final int totalArchiveBytes = file.lengthSync();
      final lowerPath = archivePath.toLowerCase();

      // ===== Single file decompressor (.gz /.bz2 /.lz4 /.zst): priority streaming, no large byte arrays stored in the whole process =====
      if (lowerPath.endsWith('.gz') &&
          !lowerPath.endsWith('.tar.gz') &&
          !lowerPath.endsWith('.tgz')) {
        await _extractSingleFileGzStream(file, destinationDir, t);
        topLevelEntries.add(p.basenameWithoutExtension(archivePath));
        t.send(1.0, 'Archive extracted successfully', force: true);
        await Future.delayed(const Duration(milliseconds: 200));
        sendCompleted();
        return;
      }
      if (lowerPath.endsWith('.bz2') && !lowerPath.endsWith('.tar.bz2') && !lowerPath.endsWith('.tbz2')) {
        await _extractSingleFile(file, destinationDir, (bytes, total) {
          return BZip2Decoder().decodeBytes(bytes);
        }, t, totalArchiveBytes, 'Decoding BZ2…');
        topLevelEntries.add(p.basenameWithoutExtension(archivePath));
        t.send(1.0, 'Archive extracted successfully', force: true);
        await Future.delayed(const Duration(milliseconds: 200));
        sendCompleted();
        return;
      }
      if (lowerPath.endsWith('.lz4') && !lowerPath.endsWith('.tar.lz4') && !lowerPath.endsWith('.tlz4')) {
        await _extractSingleFile(file, destinationDir, (bytes, total) {
          return lz4FrameDecode(bytes);
        }, t, totalArchiveBytes, 'Decoding LZ4…');
        topLevelEntries.add(p.basenameWithoutExtension(archivePath));
        t.send(1.0, 'Archive extracted successfully', force: true);
        await Future.delayed(const Duration(milliseconds: 200));
        sendCompleted();
        return;
      }
      if ((lowerPath.endsWith('.zst') || lowerPath.endsWith('.zstd')) &&
          !lowerPath.endsWith('.tar.zst') &&
          !lowerPath.endsWith('.tzst')) {
        await _extractSingleFile(file, destinationDir, (bytes, total) {
          return const ZstdDecoder().decodeBytes(bytes);
        }, t, totalArchiveBytes, 'Decoding ZSTD…');
        topLevelEntries.add(p.basenameWithoutExtension(archivePath));
        t.send(1.0, 'Archive extracted successfully', force: true);
        await Future.delayed(const Duration(milliseconds: 200));
        sendCompleted();
        return;
      }

      // =====.7z /.rar: koni_archive pure Dart decoding (RAR4/RAR5, 7z AES-256, password supported) =====
      if (ArchiveService.isKoniArchivePath(lowerPath)) {
        t.send(0.05, 'Preparing to extract…', force: true);
        actualDestDir = await ArchiveService.extractKoniArchive(
          archivePath: archivePath,
          destinationDir: destinationDir,
          password: password,
          wrapInSubfolder: true,
          onProgress: (currentFile, bytesProcessed, totalBytes, currentFileBytes,
              currentFileTotal, progress, currentIndex, totalFiles) {
            final firstSegment = currentFile.split('/').first;
            if (firstSegment.isNotEmpty) topLevelEntries.add(firstSegment);
            t.send(0.10 + progress * 0.90, currentFile,
                bytesProcessed: bytesProcessed,
                totalBytes: totalBytes,
                currentFileBytes: currentFileBytes,
                currentFileTotal: currentFileTotal,
                currentIndex: currentIndex,
                totalFiles: totalFiles);
          },
        );
        t.send(1.0, 'Archive extracted successfully', force: true);
        await Future.delayed(const Duration(milliseconds: 200));
        sendCompleted();
        return;
      }

      // ===== Archive class: ZIP / TAR / TAR.* =====
      t.send(0.05, 'Preparing to extract…', force: true);

      late Archive archive;
      // References need to be kept so that they are not closed until all files have been extracted (ZIP/TAR entries are
      // Sharing the lazy window of FileBuffer, closeSync in advance will make reading content empty/
      // Wrong data, >1MB entries even RangeError)
      InputFileStream? archiveInputToClose;
      // Note: tempTarPath has been declared at the beginning of the method (for finally cleanup) and must not be redeclared here.
      // Otherwise, the outer variable will always be null ⇒ TAR.* The temporary files left behind by decompression will never be deleted.

      if (lowerPath.endsWith('.zip') || lowerPath.contains('.zip.')) {
        // TolerantInputFileStream: Fix WinRAR (GBK filename, no UTF-8 flag) compression
        // zip throws FormatException when decoding strictly UTF-8 when reading local file header file names.
        final input = TolerantInputFileStream(archivePath);
        archiveInputToClose = input;
        // requirePasswordIfEncrypted: throws immediately when encrypting ZIP and no password is given
        // ArchivePasswordRequiredException, instead of letting the archive package extract "empty content" -
        // The latter will silently write out a bunch of 0-byte files, and users mistakenly think that the compressed package is damaged (feedback from real machines).
        archive = ArchiveService.decodeZip(
          input,
          (password != null && password.isNotEmpty) ? password : null,
          requirePasswordIfEncrypted: true,
        );
      } else if (lowerPath.endsWith('.tar')) {
        // TAR: The entry content is a lazy window, and the input stream remains open until all entries are written out (see finally)
        final input = InputFileStream(archivePath);
        archiveInputToClose = input;
        archive = TarDecoder().decodeBuffer(input);
      } else {
        // TAR.*: Prioritize using "streaming decompression outer layer → temporary TAR file → TarDecoder to read temporary files"
        t.send(0.07, 'Unwrapping outer compression…', force: true);
        tempTarPath = await _streamDecompressToTar(file, 'tar', t);

        // Same as above: the input stream for temporary TAR remains open until all entries have been written out
        final input = InputFileStream(tempTarPath);
        archiveInputToClose = input;
        archive = TarDecoder().decodeBuffer(input);
      }

      // Declare variables outside the try block so they can be accessed after the finally block
      int totalExtractBytes = 0;
      int extractedBytes = 0;

      try {
        t.send(0.28, 'Analyzing archive structure…', force: true);

        // Analyze the root directory structure to determine whether subfolders are automatically created
        final rootEntries = <String>{};
        for (int i = 0; i < archive.length; i++) {
          final name = _fixZipFilename(archive[i].name);
          if (name.isEmpty || name == '/') continue;
          final firstSegment = name.split('/').first;
          if (firstSegment.isNotEmpty) rootEntries.add(firstSegment);
        }

        final bool shouldCreateFolder;
        if (rootEntries.length == 1) {
          final singleEntry = rootEntries.first;
          final isFolder = archive.any((f) {
            final n = _fixZipFilename(f.name);
            return n == singleEntry || n.startsWith('$singleEntry/');
          }) && archive.any((f) {
            final n = _fixZipFilename(f.name);
            return n.startsWith('$singleEntry/');
          });
          shouldCreateFolder = !isFolder;
        } else {
          shouldCreateFolder = true;
        }

        if (shouldCreateFolder) {
          final archiveBaseName = p.basenameWithoutExtension(archivePath);
          actualDestDir = p.join(destinationDir, archiveBaseName);
          Directory(actualDestDir).createSync(recursive: true);
        }

        final totalFiles = archive.length;
        for (final f in archive) {
          if (f.isFile) totalExtractBytes += f.size;
        }
        for (int i = 0; i < totalFiles; i++) {
          final fileEntry = archive[i];
          final filename = _fixZipFilename(fileEntry.name);
          if (ArchiveService.isNoopExtractEntry(filename)) continue;
          final firstSegment = filename.split('/').first;
          if (firstSegment.isNotEmpty) topLevelEntries.add(firstSegment);
          final safeOutPath =
              ArchiveService.safeExtractPath(actualDestDir, filename);
          if (safeOutPath == null) {
            throw ArchiveUnsafeEntryException(fileEntry.name);
          }
          final fileTotal = fileEntry.isFile ? fileEntry.size : 0;
          // The progress is calculated based on "Extracted Bytes / Total Bytes": only counting the number of files will result in a single large file period
          // The progress of the outer circle does not move at all (user feedback "the decompression progress bar does not rotate").
          double overallProgress(int bytes) {
            if (totalExtractBytes <= 0) return 0.30 + (i / totalFiles) * 0.70;
            return (0.30 + (bytes / totalExtractBytes) * 0.70).clamp(0.30, 0.99);
          }
          t.send(overallProgress(extractedBytes), filename,
              bytesProcessed: extractedBytes,
              totalBytes: totalExtractBytes,
              currentFileBytes: 0,
              currentFileTotal: fileTotal,
              currentIndex: i + 1,
              totalFiles: totalFiles);

          final outPath = safeOutPath;
          if (fileEntry.isFile) {
            final outFile = File(outPath);
            outFile.createSync(recursive: true);
            final dynamic content = fileEntry.content;
            // When the content cannot be retrieved (the encrypted entry lacks a password, the entry is damaged, etc.), we would rather report an error in the entire package.
            // Don't silently produce 0-byte files to make users think that the compressed package is damaged.
            if (content == null && fileEntry.size > 0) {
              throw ArchiveContentUnavailableException(filename);
            }
            await _streamWriteArchiveFile(content, outFile,
                onChunkWritten: (written) {
              t.send(overallProgress(extractedBytes + written), filename,
                  bytesProcessed: extractedBytes + written,
                  totalBytes: totalExtractBytes,
                  currentFileBytes: written,
                  currentFileTotal: fileTotal,
                  currentIndex: i + 1,
                  totalFiles: totalFiles);
            });
            extractedBytes += fileEntry.size;
          } else {
            Directory(outPath).createSync(recursive: true);
          }
          if (i & 15 == 15) {
            await Future<void>.delayed(Duration.zero);
          }
        }
      } finally {
        // ✅ Close the input stream only after all files have been extracted (ZIP/TAR entry contents are all lazy windows)
        if (archiveInputToClose != null) {
          try { archiveInputToClose.closeSync(); } catch (_) {}
        }
      }

      t.send(1.0, 'Archive extracted successfully', force: true, bytesProcessed: extractedBytes, totalBytes: totalExtractBytes);
      await Future.delayed(const Duration(milliseconds: 200));
      sendCompleted();
    } catch (e, stackTrace) {
      final msg = 'Extraction failed: ${e.toString()}';
      debugPrint('$msg\n$stackTrace');
      // Reasons for failed classification reporting: Password issues are retried through a dialog on the caller's behalf, and are no longer just thrown into the log.
      final code = ArchiveService.classifyError(e);
      sendPort.send({'status': 'error', 'error': e.toString(), 'code': code});
    } finally {
      final tarTmp = tempTarPath;
      if (tarTmp != null && tarTmp.isNotEmpty) {
        try {
          final f = File(tarTmp);
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
    }
  }

  /// Single file.gz: A robust version of streaming gunzip decoding that does not retain the entire
  /// packet of bytes.
  static Future<void> _extractSingleFileGzStream(File src, String destDir, _ProgressThrottler t) async {
    final name = p.basenameWithoutExtension(src.path);
    final out = File(p.join(destDir, name))..createSync(recursive: true);

    try {
      final input = InputFileStream(src.path);
      final output = OutputFileStream(out.path);
      try {
        // Robust version of streaming gunzip: compatible with GBK FNAME and multi-member gzip (see
        // ArchiveService.gunzipDecodeStream comment)
        ArchiveService.gunzipDecodeStream(input, output);
      } finally {
        try { input.closeSync(); } catch (_) {}
        try { output.closeSync(); } catch (_) {}
      }
      t.send(0.95, 'Decoded GZ stream…');
    } finally {
    }
  }

  /// Decompress the single-file compressed package (bz2/lz4/zst, these libraries currently do not
  /// have streaming API): Small files are synchronized; large files still have to be saved, but at
  /// least the output is written in chunks to reduce peak memory.
  static Future<void> _extractSingleFile(
    File src,
    String destDir,
    List<int> Function(Uint8List bytes, int totalLen) decoder,
    _ProgressThrottler t,
    int totalBytes,
    String stageLabel,
  ) async {
    final name = p.basenameWithoutExtension(src.path);
    final out = File(p.join(destDir, name))..createSync(recursive: true);

    if (totalBytes > 128 * 1024 * 1024) {
      t.send(0.15, 'Reading $stageLabel (large file)…', force: true);
      final bytes = await src.readAsBytes();
      t.send(0.55, 'Applying decoder…', force: true);
      final decoded = decoder(Uint8List.fromList(bytes), totalBytes);
      t.send(0.88, 'Writing output…', force: true);
      await _streamWriteArchiveFile(decoded, out);
    } else {
      t.send(0.2, 'Reading…', force: true);
      final bytes = await src.readAsBytes();
      t.send(0.6, stageLabel, force: true);
      final decoded = decoder(Uint8List.fromList(bytes), totalBytes);
      t.send(0.92, 'Writing output…', force: true);
      if (decoded.isNotEmpty) {
        await out.writeAsBytes(decoded is Uint8List ? decoded : Uint8List.fromList(decoded));
      }
    }
  }
}
