import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'crypt/crypt_mount.dart';
import 'crypt/crypt_mount_service.dart';
import 'crypt/crypt_operations.dart';
import 'crypt/vault_crypt_service.dart';

/// In-place encryption directory "new file automatic encryption" service.
///
/// ## Background (User Expectation) In-place encryption is a one-time action: it ends after
/// encrypting the files in the directory at that time. From then on, new files written by external
/// apps such as cameras into the encrypted directory will always be clear text. After the user
/// selects "Do not encrypt directory name", the directory name remains unchanged, and the new photo
/// falls directly inside the ciphertext directory**, leaving only one step of "finding plaintext →
/// encrypting in place" - this service is responsible for this step, which is divided into two
/// layers:
///
/// **B. Real-time monitoring**: Kotlin `CryptWatchForegroundService` (front-end service +
/// FileObserver) pushes back new file events and encrypts them in place after the silent period
/// (writing is completed and the size is stable). **A. Back-up encryption**: When App
/// starts/service starts/listening table changes, run
/// [CryptOperations.mergeNewFilesIntoEncryptedDir] for all registered container directories (that
/// is, the same set of logic for manually "encrypting new files"), and make up for the files that
/// were missed when the service is not running.
///
/// ## Security Boundary
/// - Only encryption (protection direction), no decryption; master password comes from CryptProfile (secure storage),
/// Does not require safe session unlocking - PIN Access protection protects "viewing", while encryption only makes files less visible.
/// - The listening table comes from the [CryptMountService.loadInPlaceContainerDirs] registration table,
/// Filter the root directory level path of the whole machine (historical error configuration, see [CryptMountService.isStorageRootPath]).
/// - New files in directory name encryption (standard) mode fall into **plaintext sibling directories with the same name**: this service will
/// The directory is also included in the monitoring (if it exists, it will be monitored directly; if it does not exist, it will be registered as pending and will be monitored natively.
/// Its parent directory, the camera will automatically rotate as soon as it is rebuilt), event trigger [anti-shake merged] - supplement the old version
/// The empty window of "Only once when the app is opened/service is started" (2026-10-02 user reported:
/// If the camera cannot detect the encrypted directory, it will rebuild the plaintext directory, and the new photos will remain in plaintext between the two attempts).
class CryptAutoEncryptService extends ChangeNotifier {
  CryptAutoEncryptService._();
  static final CryptAutoEncryptService instance = CryptAutoEncryptService._();

  static const _channel = MethodChannel('com.n1g31.z3nf113/crypt_watch');
  static const String _kEnabledKey = 'crypt_auto_encrypt_enabled';

  /// "Automatically associate local encrypted files" switch ("Automatically associate" area of the
  /// settings page).
  ///
  /// Semantics (2026-10-24 user decision): **Automatically identify and register existing local
  /// in-place encrypted files** into the "In-place Encrypted Directory Registration Form"
  /// ([CryptMountService.addEncryptedDir]), and then browse and decrypt normally; **No longer**
  /// activate real-time monitoring to encrypt newly written files (that is the behavior of the old
  /// switch `_enabled`, which has been offline from the settings page, and the code is retained for
  /// rollback).
  ///
  /// Determination occurs when browsing the directory (the directory list has been read out, see
  /// `FileManagerProvider._ephemeralMountForDir`) - no full scan, zero extra IO.
  static const String _kAssocLocalKey = 'crypt_auto_assoc_local_enabled';

  /// "Automatically associate with remote encrypted files" switch: When browsing the remote
  /// directory, use the pulled list to determine the ciphertext. If it is hit, it will be
  /// registered as "Associate with the remote encrypted directory"
  /// ([CryptMountService.addRemoteEncryptedDir]). It can then be opened and decrypted in the safe
  /// with the plaintext name. There is also no additional network request initiated.
  static const String _kAssocRemoteKey = 'crypt_auto_assoc_remote_enabled';

  /// Event silent period: wait this long after the last file event before taking action
  /// (camera/download is progressive writing).
  static const Duration quiescence = Duration(seconds: 5);

  /// Merge anti-shake of plaintext sibling directories with the same name: camera continuous
  /// shooting/recording is written progressively in batches, with a longer silent period than a
  /// single file; merge itself will skip encrypted items, and triggering it several times will have
  /// no side effects.
  static const Duration shadowMergeQuiescence = Duration(seconds: 15);

  /// Size stability review interval and tolerance
  static const Duration _stabilityRecheck = Duration(milliseconds: 1200);

  /// The temporary file suffix of the encryption layer (see CryptOperations.tmpSuffix), skip
  /// directly in the event
  static const String _cryptTmpSuffix = '.zencrypt_tmp';

  bool? _enabled;
  bool get enabled => _enabled ?? false;

  /// The currently monitored container directory (filtered storage root) for display on the
  /// settings page
  List<String> _watchedDirs = const [];
  List<String> get watchedDirs => _watchedDirs;

  /// Whether the native listening service has been started
  bool _serviceStarted = false;
  bool get serviceStarted => _serviceStarted;

  /// See [_kAssocLocalKey]. Off by default.
  bool? _assocLocal;
  bool get autoAssociateLocal => _assocLocal ?? false;

  /// See [_kAssocRemoteKey]. Off by default.
  bool? _assocRemote;
  bool get autoAssociateRemote => _assocRemote ?? false;

  bool _initialized = false;
  final Map<String, Timer> _pendingTimers = {};
  final Map<String, int> _lastKnownSize = {};
  final Set<String> _catchUpBusyDirs = {};

  /// Plaintext sibling directory with the same name → ciphertext container directory (only
  /// available in standard configuration). The events in these directories are encrypted without
  /// doing anything, but trigger the merging of the entire directory after de-shaping.
  final Map<String, String> _shadowPlainToCipher = {};
  Map<String, String> get shadowPlainToCipher =>
      Map.unmodifiable(_shadowPlainToCipher);

  final Map<String, Timer> _shadowMergeTimers = {};

  /// Shadow plaintext directory polling guarantee (2026-10-03): The FileObserver event chain is
  /// unreliable or even completely silent in some environments (writing by other apps on Android
  /// 11+ FUSE) - the three-wheel real machine failure report will only take effect after
  /// restarting. Polling does not rely on any events and directly checks the disk: the shadow
  /// directory exists and is not empty → perform the same anti-shake merge as the event. When the
  /// event chain is normal, merge is idempotent and skipped in advance, and polling only checks a
  /// few stats; when the event chain is misfired, it is the only effective path.
  static const Duration shadowPollInterval = Duration(seconds: 30);
  Timer? _shadowPollTimer;

  /// Callback after the shadow plaintext directory is successfully merged into the ciphertext
  /// container (the provider registers it to refresh all local tabs): After the plaintext directory
  /// of the same name reconstructed by the camera is merged, the coexistence state of "ciphertext +
  /// plaintext with the same name" automatically converges into one, without the need for the user
  /// to manually refresh (end of user report on 2026-10-02).
  Future<void> Function()? onMergeCompleted;

  /// Forensic log switch (must be false for release; temporarily set to true when troubleshooting
  /// automatic encryption issues, logs are placed in the public
  /// directory.nomedia/crypt_auto_encrypt.log, mounted disk /MTP for direct reading). 2026-10-03
  /// Automatic encryption four-round troubleshooting + SMB Freeze forensics are all completed (the
  /// user has confirmed that both merged encryption and freeze repair are effective), press the red
  /// line to change back to false.
  static bool logEnabled = false;

  /// Forensic log file (under the public directory.nomedia, it can also be read through MTP/mount
  /// without adb). Only the life cycle and addition/merging results are recorded; exceeding 256KB
  /// are halved; any failures are silently ignored.
  static const String _logFilePath =
      '/storage/emulated/0/Z3nF113/.nomedia/crypt_auto_encrypt.log';

  static Future<void> _log(String message) async {
    if (!logEnabled) return;
    try {
      final f = File(_logFilePath);
      if (await f.exists()) {
        final len = await f.length();
        if (len > 256 * 1024) {
          final bytes = await f.readAsBytes();
          final keep = bytes.sublist(bytes.length ~/ 2);
          // After cutting in half, align it to the beginning of the next line to avoid the first line being incomplete.
          var start = 0;
          while (start < keep.length && keep[start] != 0x0A) {
            start++;
          }
          await f.writeAsBytes(
            start < keep.length ? keep.sublist(start + 1) : keep,
          );
        }
      } else {
        await f.parent.create(recursive: true);
      }
      final now = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final ts = '${two(now.month)}-${two(now.day)} '
          '${two(now.hour)}:${two(now.minute)}:${two(now.second)}.'
          '${now.millisecond.toString().padLeft(3, '0')}';
      await f.writeAsString('[$ts] $message\n', mode: FileMode.append);
    } catch (_) {}
  }

  /// Initialization: read switches, register event channels, start/refresh listening according to
  /// the registration list. Called in the main.dart startup sequence (requires Platform channel to
  /// be available).
  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      _enabled = prefs.getBool(_kEnabledKey) ?? false;
      _assocLocal = prefs.getBool(_kAssocLocalKey) ?? false;
      _assocRemote = prefs.getBool(_kAssocRemoteKey) ?? false;
    } catch (_) {
      _enabled = false;
      _assocLocal = false;
      _assocRemote = false;
    }
    _channel.setMethodCallHandler(_handleNativeCall);
    // Registration table changes (new in-place encryption completed/decryption logout) → refresh listening table
    CryptMountService.onInPlaceContainerDirsChanged = (_) => refreshWatchPaths();
    await refreshWatchPaths();
    if (enabled) {
      unawaited(runCatchUp());
    }
    notifyListeners();
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    // issue #92: The 6-hour quota of the dataSync front-end service has expired, and the native notification has been removed and stopSelf has been removed.
    // Here, the automatic encryption switch is turned off simultaneously to prevent the UI from still displaying "Monitoring".
    if (call.method == 'onServiceTimeout') {
      debugPrint('[Z3nF113] crypt watch foreground service timed out by system');
      unawaited(setEnabled(false));
      return null;
    }
    if (call.method != 'onFileChanged') return null;
    final args = call.arguments as Map?;
    if (args == null) return null;
    final dir = args['dir'] as String?;
    final name = args['name'] as String?;
    final event = args['event'] as String?;
    if (dir == null || name == null || event == null) return null;
    _onNativeEvent(dir, name, event);
    return null;
  }

  // ── Switch and monitoring table ─────────────────────────────────────────────────────

  /// Callback when the status of the two "automatic association" switches changes (for
  /// FileManagerProvider to refresh the encrypted mount point). When the switch is turned off, the
  /// previously automatically registered directories will be recycled. The browsing page must be
  /// displayed again by clicking "Normal Files" immediately, otherwise the user will see "Decrypted
  /// display after turning it off".
  static Future<void> Function()? onAutoAssocChanged;

  /// "Auto-association" two switches: only the disk placement switch + notification UI, without any
  /// scanning/monitoring.
  ///
  /// The actual determination occurs when browsing the directory (the list is already in memory),
  /// so the cost of opening is 0. **Close** needs to do one thing: recycle the directories that
  /// have been automatically registered by this switch (locally entered into the "In-situ Encrypted
  /// Directory Registration Form", remotely entered into the "Associated Remote Encrypted
  /// Directory") - the registration form itself does not record the source, so there is another
  /// account (see [CryptMountService.loadAutoAssocLocalDirs] / [RemoteCryptDirRecord.source]). The
  /// directory registered by the encryption operation itself is not within the scope of recycling.
  Future<void> setAutoAssociateLocal(bool value) async {
    _assocLocal = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kAssocLocalKey, value);
    } catch (_) {}
    if (!value) {
      await CryptMountService.purgeAutoAssocLocalDirs();
    }
    notifyListeners();
    await onAutoAssocChanged?.call();
  }

  Future<void> setAutoAssociateRemote(bool value) async {
    _assocRemote = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kAssocRemoteKey, value);
    } catch (_) {}
    if (!value) {
      await CryptMountService.purgeAutoRemoteEncryptedDirs();
    }
    notifyListeners();
    await onAutoAssocChanged?.call();
  }

  /// Setting page switch
  Future<void> setEnabled(bool value) async {
    _enabled = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kEnabledKey, value);
    } catch (_) {}
    notifyListeners();
    if (value) {
      await refreshWatchPaths();
      unawaited(runCatchUp());
    } else {
      await _stopNative();
      _serviceStarted = false;
      _syncShadowPollTimer();
      notifyListeners();
    }
  }

  /// Reread the container directory from the registry and apply it to the native listener
  /// (dangerous paths such as storage roots are filtered here)
  Future<void> refreshWatchPaths() async {
    final plan = await _resolveWatchPlan();
    _watchedDirs = plan.watchDirs;
    unawaited(_log(
      'refreshWatchPaths: enabled=$enabled, containers=${plan.containerDirs.length}, '
      'watch=${plan.watchDirs.length}, pending=${plan.pending.length}, '
      'shadows=${_shadowPlainToCipher.length}',
    ));
    if (enabled) {
      if (plan.watchDirs.isEmpty && plan.pending.isEmpty) {
        // There is no directory to monitor: stop the front-end service and save a permanent notification
        await _stopNative();
        _serviceStarted = false;
      } else {
        try {
          await _channel.invokeMethod('start', {
            'paths': plan.watchDirs,
            // A plaintext sibling directory with the same name that does not yet exist: monitor its parent directory natively, and switch to regular monitoring when it appears.
            'pendingPaths': plan.pending,
            'title': 'Z3nF113 Auto-Encrypt',
            'contentText': 'Protecting ${plan.containerDirs.length} encrypted folders',
          });
          _serviceStarted = true;
        } catch (e) {
          debugPrint('[CryptAutoEncrypt] start watch service failed: $e');
          _serviceStarted = false;
        }
      }
    }
    _syncShadowPollTimer();
    // Empty plan self-healing retry (2026-10-03 Evidence collection: resolvePlan is all 0 at a certain start and thereafter
    // Never rerun ⇒ Monitoring/polling overall idle). Boot early mountpoint/master password configuration may not have been
    // ready (getMasterConfig returns null ⇒ source B skips all), the retry window overwrites it.
    if (enabled && plan.containerDirs.isEmpty) {
      if (_emptyPlanRetries < 5) {
        _emptyPlanRetries++;
        unawaited(_log('plan empty, retry #$_emptyPlanRetries in 10s'));
        Future.delayed(const Duration(seconds: 10), () {
          if (enabled) unawaited(refreshWatchPaths());
        });
      } else {
        unawaited(_log('plan empty, retries exhausted'));
      }
    } else if (plan.containerDirs.isNotEmpty) {
      _emptyPlanRetries = 0;
    }
    notifyListeners();
  }

  /// Empty plan continuous retry count (reset to zero if successfully parsed to the container)
  int _emptyPlanRetries = 0;

  /// Polling guaranteed start and stop: there is a shadow directory and the switch is on → periodic
  /// polling; otherwise cancelled.
  void _syncShadowPollTimer() {
    if (enabled && _shadowPlainToCipher.isNotEmpty) {
      _shadowPollTimer ??= Timer.periodic(shadowPollInterval, (_) {
        unawaited(_pollShadowDirs());
      });
    } else {
      _shadowPollTimer?.cancel();
      _shadowPollTimer = null;
    }
  }

  /// Polling guarantee: the shadow plaintext directory exists and is not empty → perform the same
  /// anti-shake merge as the event. Only check whether the direct sub-items have content (merge
  /// itself will skip the encrypted items, leaving the empty directory for the camera to continue
  /// writing, to avoid mkdir being deleted by us and causing the camera to report an error).
  Future<void> _pollShadowDirs() async {
    if (!enabled || _shadowPlainToCipher.isEmpty) return;
    // Snapshot traversal: There is await in the loop, _resolveWatchPlan may clear/refill the original table concurrently
    // (Dart will throw ConcurrentModificationError when modifying the Map during iteration).
    final snapshot = Map.of(_shadowPlainToCipher);
    for (final entry in snapshot.entries) {
      final plainDir = entry.key;
      final cipherDir = entry.value;
      try {
        final dir = Directory(plainDir);
        if (!await dir.exists()) continue;
        var hasContent = false;
        await for (final _ in dir.list(followLinks: false)) {
          hasContent = true;
          break;
        }
        if (!hasContent) continue;
        unawaited(_log('poll: non-empty shadow dir $plainDir -> merge'));
        _onShadowPlainDirEvent(plainDir, cipherDir, 'poll');
      } catch (_) {}
    }
  }

  Future<void> _stopNative() async {
    try {
      await _channel.invokeMethod('stop');
    } catch (_) {}
  }

  /// Watch plan → Mount point cache of container directory (_resolveWatchPlan is populated,
  /// merge/catchUp is reused first to avoid repeated parsing of configuration/derived keys for each
  /// merge).
  final Map<String, CryptMountPoint> _containerMounts = {};

  /// Monitoring plan (two sources, the criteria are completely the same as the safe "encryption in
  /// place" list):
  ///
  /// Source A: `loadInPlaceContainerDirs` - "Encrypted overall but **directory name remains in
  /// plain text**" container registration table (mount point root form, encryptDirectory's else
  /// branch registration).
  ///
  /// Source B: `loadEncryptedDirs` - The **parent directory** registered with in-place encryption
  /// (such as /DCIM), and the **ciphertext name subdirectory** below it is a container in the form
  /// of "directory name encryption" (/DCIM/Camera → /DCIM/jX0p4...). This form never enters the
  /// table of source A - 2026-10-02 fault report: Only access source A ⇒ Directory name encryption
  /// scenario monitoring table is always empty ⇒ Automatic encryption of the entire link is idle,
  /// real-time and catch-up are all invalid, and only manual "encrypted new files" can be used.
  ///
  /// product:
  /// - [WatchPlan.containerDirs]: Existing ciphertext container directory (processing object of catch-up);
  /// - [WatchPlan.watchDirs]: containerDirs + **existing** plaintext sibling directory with the same name
  /// (The one reconstructed by the camera, directly monitored and event triggered);
  /// - [WatchPlan.pending]: **The plaintext sibling directory of the same name does not yet exist** (native monitoring parent directory,
  /// When it appears, it will be changed to normal), and it will be registered in [_shadowPlainToCipher] for event offloading.
  Future<_WatchPlan> _resolveWatchPlan() async {
    final containerDirs = <String>[];
    final watchDirs = <String>[];
    final pending = <String>[];
    final seen = <String>{};
    _shadowPlainToCipher.clear();
    _containerMounts.clear();

    Future<void> collectContainer(
      String container,
      CryptMountPoint? mount,
    ) async {
      if (!seen.add(p.normalize(container))) return;
      if (mount != null) {
        _containerMounts[p.normalize(container)] = mount;
      }
      try {
        final type = await FileSystemEntity.type(container);
        if (type != FileSystemEntityType.directory) return;
      } catch (_) {
        return;
      }
      containerDirs.add(container);
      watchDirs.add(container);

      // Derivation of plaintext sibling directories with the same name (only for directory name encryption configuration; the plaintext name container cannot decode different names.
      // shadowPlainDirFor returns null, naturally skipped).
      String? shadowPath;
      if (mount != null) {
        try {
          final cipherName = p.basename(container);
          if (CryptOperations.isCipherDirName(cipherName, mount)) {
            final plainName = mount.crypt.decryptDirName(cipherName);
            shadowPath = shadowPlainDirFor(container, plainName);
            if (shadowPath != null) {
              _shadowPlainToCipher[shadowPath] = container;
            }
          }
        } catch (_) {}
      }
      if (shadowPath == null) return;
      try {
        final t = await FileSystemEntity.type(shadowPath);
        if (t == FileSystemEntityType.directory) {
          // Already exists (the camera has been rebuilt): listen directly, and the event will be merged into the offload
          watchDirs.add(shadowPath);
          unawaited(_log('container: $container, shadow exists: $shadowPath'));
        } else {
          pending.add(shadowPath);
          unawaited(_log('container: $container, shadow pending: $shadowPath'));
        }
      } catch (_) {
        pending.add(shadowPath);
        unawaited(_log('container: $container, shadow pending(err): $shadowPath'));
      }
    }

    // ── Source A: Container registration table with directory name in clear text ──
    for (final dir in await CryptMountService.loadInPlaceContainerDirs()) {
      if (CryptMountService.isStorageRootPath(dir)) continue;
      // If the mount parsing fails, the listener will still be registered (catch-up will parse it again internally)
      final mount = await _resolveMountForDir(dir);
      await collectContainer(dir, mount);
    }

    // ── Source B: In-place encryption parent directory registration table → scan the ciphertext name subdirectory under it ──
    try {
      final registered = await CryptMountService.loadEncryptedDirs();
      unawaited(_log(
        'sourceB: registered parents=${registered.length}: $registered',
      ));
      for (final parentPath in registered) {
        if (parentPath.isEmpty) continue;
        bool parentExists;
        try {
          parentExists = await Directory(parentPath).exists();
        } catch (_) {
          parentExists = false;
        }
        if (!parentExists) {
          unawaited(_log('sourceB: parent missing, skip: $parentPath'));
          continue; // stale records
        }
        final parentMount = await _resolveMountForDir(parentPath);
        if (parentMount == null) {
          // Startup early master password configuration may not be ready - dot + rely on refreshWatchPaths
          // Empty plan retry self-healing (2026-10-03 evidence collection: here was silently skipped ⇒ all 0 idling)
          unawaited(
            _log('sourceB: no mount for parent, skip: $parentPath'),
          );
          continue;
        }
        final List<FileSystemEntity> children;
        try {
          children =
              await Directory(parentPath).list(followLinks: false).toList();
        } catch (e) {
          unawaited(_log('sourceB: list failed $parentPath: $e'));
          continue;
        }
        for (final entity in children) {
          if (entity is! Directory) continue;
          final name = p.basename(entity.path);
          // Criteria for having the same origin as safe list/merge②: round trip verification
          final cipher = CryptOperations.isCipherDirName(name, parentMount);
          unawaited(_log('sourceB: child=$name cipher=$cipher'));
          if (!cipher) continue;
          await collectContainer(p.normalize(entity.path), parentMount);
        }
      }
    } catch (e) {
      unawaited(_log('sourceB FAILED: $e'));
    }

    unawaited(_log(
      'resolvePlan: containers=${containerDirs.length}, '
      'watch=${watchDirs.length}, pending=${pending.length}, '
      'shadows=${_shadowPlainToCipher.length}',
    ));
    return _WatchPlan(
      containerDirs: containerDirs,
      watchDirs: watchDirs,
      pending: pending,
    );
  }

  /// The path to the "plaintext sibling directory with the same name" is derived from the
  /// ciphertext container directory and the decrypted plaintext name. Returns null if the plaintext
  /// name is empty, has the same name as the container directory (unencrypted directory name is
  /// configured), or has the same path.
  @visibleForTesting
  static String? shadowPlainDirFor(String containerDir, String plainName) {
    if (plainName.isEmpty) return null;
    final candidate = p.join(p.dirname(containerDir), plainName);
    if (p.equals(candidate, containerDir)) return null;
    return candidate;
  }

  // ── Real-time event processing (B) ──────────────────────────────────────────────────

  void _onNativeEvent(String dir, String name, String event) {
    // The incident of the plaintext sibling directory with the same name: Encrypt in place without doing anything (that will leave "the plaintext directory containing ciphertext"
    // The four are not like), but the entire directory is merged into the ciphertext container after anti-shaking.
    final cipherDir = _shadowPlainToCipher[dir];
    if (cipherDir != null) {
      _onShadowPlainDirEvent(dir, cipherDir, event);
      return;
    }
    // Backslash compatibility: FileObserver returns with delimiter differences for some ROM
    final normalized = name.replaceAll('\\', '/');
    if (normalized.isEmpty || normalized.contains('/')) {
      // Only direct subkeys of the listening directory are processed; paths containing delimiters are not within the responsibility of this layer.
      // (FileObserver is non-recursive and will not appear normally; defensively ignored)
      return;
    }
    final path = p.join(dir, normalized);
    final base = p.basename(path);

    if (event == 'delete' || event == 'delete_self' || event == 'move_self') {
      _pendingTimers.remove(path)?.cancel();
      _lastKnownSize.remove(path);
      return;
    }
    if (!shouldConsiderForEncryption(base)) return;

    // Record the current size for comparison after the quiet period
    () async {
      try {
        final s = await File(path).stat();
        _lastKnownSize[path] = s.size;
      } catch (_) {}
    }();

    // Silent period anti-shake: continuous writing will continuously reset the timer
    _pendingTimers.remove(path)?.cancel();
    _pendingTimers[path] = Timer(quiescence, () => _processQuietFile(path));
  }

  /// Plaintext sibling directory events with the same name: Any write class event (including create
  /// where the directory itself is rebuilt) is reset and incorporated into anti-shake; the delete
  /// class only clears the timer. merge is idempotent (skips encrypted items), triggering it
  /// several times has no side effects.
  void _onShadowPlainDirEvent(
    String plainDir,
    String cipherDir,
    String event,
  ) {
    unawaited(_log('shadow event: $event on $plainDir'));
    if (event == 'delete' || event == 'delete_self' || event == 'move_self') {
      // The directory was deleted (maybe by our own merge): clear the anti-shake and wait for the original pending to be corrected.
      _shadowMergeTimers.remove(plainDir)?.cancel();
      return;
    }
    _shadowMergeTimers.remove(plainDir)?.cancel();
    _shadowMergeTimers[plainDir] = Timer(shadowMergeQuiescence, () {
      _shadowMergeTimers.remove(plainDir);
      unawaited(_mergeShadowIntoCipher(plainDir, cipherDir));
    });
  }

  Future<void> _mergeShadowIntoCipher(String plainDir, String cipherDir) async {
    if (_catchUpBusyDirs.contains(cipherDir)) return;
    _catchUpBusyDirs.add(cipherDir);
    unawaited(_log('shadow merge start: $plainDir -> $cipherDir'));
    try {
      // The container no longer exists (decrypted/manually deleted): clear the stale mapping and re-parse the listening table,
      // Otherwise, the event/poll will kill the mapping and continue to idle (2026-10-03 log: 13 times
      // Directory not found noise).
      if (!await Directory(cipherDir).exists()) {
        if (_shadowPlainToCipher.remove(plainDir) != null) {
          unawaited(
            _log('shadow merge: cipher dir gone, refresh: $cipherDir'),
          );
          unawaited(refreshWatchPaths());
        }
        return;
      }
      final mount = _containerMounts[p.normalize(cipherDir)] ??
          await _resolveMountForDir(cipherDir);
      if (mount == null) {
        debugPrint(
          '[CryptAutoEncrypt] shadow merge: no mount for $cipherDir, deferred',
        );
        unawaited(_log('shadow merge: no mount for $cipherDir, deferred'));
        return;
      }
      final ops = CryptOperations(mount);
      final merged = await ops.mergeNewFilesIntoEncryptedDir(cipherDir);
      unawaited(_log('shadow merge done: merged=$merged into $cipherDir'));
      if (merged > 0) {
        debugPrint(
          '[CryptAutoEncrypt] shadow $plainDir merged $merged items into $cipherDir',
        );
        final cb = onMergeCompleted;
        if (cb != null) {
          try {
            await cb();
          } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint(
        '[CryptAutoEncrypt] shadow merge failed ($plainDir → $cipherDir): $e',
      );
      unawaited(_log('shadow merge FAILED ($plainDir -> $cipherDir): $e'));
    } finally {
      _catchUpBusyDirs.remove(cipherDir);
    }
  }

  /// File name level filtering (pure logic for test reuse): Hidden files, encryption layer
  /// temporary files, and common temporary/intermediate files do not participate in automatic
  /// encryption.
  @visibleForTesting
  static bool shouldConsiderForEncryption(String baseName) {
    if (baseName.isEmpty || baseName.startsWith('.')) return false;
    if (baseName.endsWith(_cryptTmpSuffix)) return false;
    if (baseName.endsWith('.zw')) return false; // remote_crypt_file temporary ciphertext
    if (baseName.endsWith('.tmp') || baseName.endsWith('.part') || baseName.endsWith('.crdownload')) {
      return false;
    }
    return true;
  }

  /// Quiet period expires: make final judgment and encrypt
  Future<void> _processQuietFile(String path) async {
    _pendingTimers.remove(path);
    final sizeAtEvent = _lastKnownSize.remove(path);
    try {
      final f = File(path);
      if (!await f.exists()) return;
      final type = await FileSystemEntity.type(path);
      if (type != FileSystemEntityType.file) return;

      // Size stability review: still growing (large file copy/camera burst shooting) → wait for another round
      var stat = await f.stat();
      if (sizeAtEvent != null && stat.size != sizeAtEvent) {
        await Future<void>.delayed(_stabilityRecheck);
        if (!await f.exists()) return;
        final next = await f.stat();
        if (next.size != stat.size) return; // Still writing, give up this round (the next event will come again)
        stat = next;
      }

      // Already ciphertext (rclone magic header) → not moving
      if (await CryptOperations.isEncryptedFile(path)) return;

      final mount = await _resolveMountForDir(p.dirname(path));
      if (mount == null) {
        // Master password unavailable/unable to locate file: leave it to next catch-up
        debugPrint('[CryptAutoEncrypt] no mount for ${p.dirname(path)}, deferred to catch-up');
        unawaited(_log('in-place: no mount for ${p.dirname(path)}, deferred'));
        return;
      }
      final ops = CryptOperations(mount);
      final encryptedPath = await ops.encryptFile(path);
      debugPrint('[CryptAutoEncrypt] auto-encrypted: $path -> $encryptedPath');
      unawaited(_log('in-place encrypted: $path'));
    } catch (e) {
      debugPrint('[CryptAutoEncrypt] auto-encrypt failed for $path: $e');
      unawaited(_log('in-place encrypt FAILED: $path : $e'));
    }
  }

  // ── Fill in the bottom of the pocket (A) ──────────────────────────────────────────────────

  /// Run "Encrypt New Files" on all registered container directories.
  ///
  /// Reuse the same set of manual entries [CryptOperations.mergeNewFilesIntoEncryptedDir]: ① The
  /// plaintext files mixed into the container are encrypted in place; ② (standard configuration)
  /// the entire tree of plaintext sibling directories with the same name is encrypted and merged.
  /// Failures do not affect each other, directory by directory try/catch.
  Future<void> runCatchUp() async {
    // Only ciphertext container directories are processed; plaintext sibling directories with the same name are overwritten by the ② logic of merge (including real-time merge)
    final dirs = (await _resolveWatchPlan()).containerDirs;
    unawaited(_log('catchUp: dirs=${dirs.length}'));
    // Be careful not to overwrite _watchedDirs with containerDirs: watchedDirs also contains
    // Existing shadow plaintext directory (refreshWatchPaths is responsible for this, only the bottom-up merge is done here).
    for (final dir in dirs) {
      if (_catchUpBusyDirs.contains(dir)) continue;
      _catchUpBusyDirs.add(dir);
      try {
        final mount = _containerMounts[p.normalize(dir)] ??
            await _resolveMountForDir(dir);
        if (mount == null) {
          unawaited(_log('catchUp: no mount for $dir, skipped'));
          continue;
        }
        final ops = CryptOperations(mount);
        final merged = await ops.mergeNewFilesIntoEncryptedDir(dir);
        if (merged > 0) {
          debugPrint('[CryptAutoEncrypt] catch-up merged $merged items into $dir');
          unawaited(_log('catchUp merged $merged into $dir'));
        }
      } catch (e) {
        debugPrint('[CryptAutoEncrypt] catch-up failed for $dir: $e');
        unawaited(_log('catchUp FAILED for $dir: $e'));
      } finally {
        _catchUpBusyDirs.remove(dir);
      }
    }
    notifyListeners();
  }

  /// Locate the encryption configuration for the container directory (the same name logic of the
  /// headless version of vault_explorer): Match the persistent mount point first, otherwise parse
  /// the encrypted file according to the path (binding takes precedence) to build a temporary mount
  /// point. Different from vault_explorer: **no persistence** new mount point, no password box
  /// popup.
  Future<CryptMountPoint?> _resolveMountForDir(String dirPath) async {
    final mounts = await CryptMountService.loadMountPoints();
    for (final m in mounts) {
      if (m.isSandboxMode || CryptMountService.isStorageRootPath(m.physicalPath)) {
        continue;
      }
      if (m.containsPath(dirPath)) return m;
    }
    try {
      final master = await VaultCryptService.instance.getMasterConfig(path: dirPath);
      if (master == null) return null;
      final parentDir = p.dirname(dirPath);
      return CryptMountPoint(
        physicalPath: parentDir,
        config: master,
        name: p.basename(parentDir),
        isSandboxMode: false,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    _shadowPollTimer?.cancel();
    _shadowPollTimer = null;
    super.dispose();
  }
}

/// The result of a watch table resolution (see [_resolveWatchPlan]).
class _WatchPlan {
  final List<String> containerDirs;
  final List<String> watchDirs;
  final List<String> pending;
  const _WatchPlan({
    required this.containerDirs,
    required this.watchDirs,
    required this.pending,
  });
}
