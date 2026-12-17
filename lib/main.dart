import 'dart:io';
import 'dart:async';
import 'dart:isolate';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'package:provider/provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:media_kit/media_kit.dart';
import 'services/remote/smart_fallback_client.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:audio_service/audio_service.dart';

import 'core/theme.dart';
import 'core/icon_fonts/broken_icons.dart';
import 'core/navigator_key.dart';
import 'providers/file_manager_provider.dart';
import 'providers/media_provider.dart';
import 'services/preferences_service.dart';
import 'services/debug_log_service.dart';
import 'services/startup_gate.dart';
import 'services/webdav_debug_log.dart';
import 'services/thumb_byte_cache.dart';
import 'services/ui_stall_watchdog.dart';
import 'services/tap_latency_probe.dart';
import 'services/input_trace_messenger.dart';
import 'services/mpv_audio_output_service.dart';
import 'services/cache_clean_service.dart';
import 'services/crash_forensics_service.dart';
import 'ui/widgets/privacy_policy_dialog.dart';
import 'ui/widgets/gesture_slop_scope.dart';
import 'services/network_connections_service.dart';
import 'services/share_intent_service.dart';
import 'services/pin_service.dart';
import 'services/recycle_bin_service.dart';
import 'services/audio_background_handler.dart';
import 'ui/screens/home_screen.dart';
import 'ui/screens/internal_file_picker_screen.dart';
import 'ui/screens/audio_player/audio_player_screen.dart';
import 'ui/screens/remote_guard_screen.dart';
import 'services/remote_guard_service.dart';
import 'services/update_apk_cache.dart';
import 'services/crypt_auto_encrypt_service.dart';
import 'services/system_file_picker_service.dart';
import 'services/install_status_service.dart';

final GlobalKey<_Z3nF113AppState> appStateKey = GlobalKey<_Z3nF113AppState>();


void main() {
  runZonedGuarded(
    () async {
      Z3nF113Binding.ensureInitialized();
      DebugLogService.instance.addAppLine('[boot] in-app log capture started');
      final messenger = ServicesBinding.instance.defaultBinaryMessenger;
      if (messenger is InputTraceMessenger) {
        messenger.verifyInstalled();
      } else {
        WebdavDebugLog.logAlways(
          '[input] BinaryMessenger not attached: ${messenger.runtimeType}',
        );
      }

      // Image decoding cache upper limit (purely synchronous memory parameters, no await, does not affect startup timing).
      _configureImageCache();

      // Click-latency forensic probe (2026-11-27): distinguishes "click swallowed" from "click delayed".
      // It only monitors pointer events and frame consumption; overhead is negligible. Logs go through logAlways and are available in release builds too.
      TapLatencyProbe.start();

      // Capture Flutter framework errors to prevent crashes in release mode
      FlutterError.onError = (FlutterErrorDetails details) {
        FlutterError.presentError(details);
        debugPrint('[Z3nF113] Flutter error: ${details.exception}');
        debugPrint('[Z3nF113] Flutter error stack: ${details.stack}');
        // ⚠️ Also written to the diagnostic log file: framework errors **do not kill the process**; the user only sees
        // "The UI is unresponsive; tapping does nothing", while debugPrint only goes to logcat ⇒ the user never sees it.
        // ⇒ This kind of error is completely invisible on a real device. See [_logRuntimeError] for details.
        _logRuntimeError('Framework error', details.exception, details.stack);
        // Crash forensics: framework-layer errors are also recorded. They usually don't kill the process, but they are often what the user sees
        // as "the source of the abnormal behavior", and the timestamp can be cross-checked with the original report.
        // The internal try/catch in recordError will never affect this code path.
        CrashForensicsService.recordError(
          'FlutterError',
          details.exception,
          details.stack,
        );
      };

      // MediaKit.ensureInitialized() loads libmpv.so. On armv7 devices where the
      // native library may be missing (e.g. when media_kit jars for armeabi-v7a
      // are not packaged), an uncaught error here would prevent runApp() from
      // executing, resulting in a white screen. Wrap in try-catch so the app
      // always launches; media playback will simply be unavailable if it fails.
      try {
        MediaKit.ensureInitialized();
      } catch (e) {
        debugPrint('[Z3nF113] MediaKit.ensureInitialized failed: $e');
      }
      // Crash scene preservation: save the log of the last run as `webdav_debug.log.prev`,
      // Start a new `[boot]` sequence (otherwise the preserved scene would be flooded by this process's logs).
      // Synchronous I/O with a 2 MB cap; placed after MediaKit initialization and before the first log.
      // The diagnostic log switch is user-controlled in settings, so preferences must be read before deciding whether to preserve the scene.
      try {
        await PreferencesService.init();
      } catch (e) {
        debugPrint('[Z3nF113] PreferencesService.init failed: $e');
      }
      WebdavDebugLog.enabled = PreferencesService.getDebugLoggingEnabled();
      WebdavDebugLog.snapshotPrevious();
      WebdavDebugLog.log('[boot] MediaKit ok');
      WebdavDebugLog.log('[boot] prefs ok');

      // Start milestone sentinel (**diagnostic builds only**).
      //
      // When `WebdavDebugLog.enabled == false`, `log()` returns immediately, so release builds have zero overhead;
      // Once enabled, these lines are the only way to answer "which step did the crash occur at" when troubleshooting on a real device **without adb**:
      // The last milestone reached identifies the initialization phase where the fault occurred; **no lines at all** means the crash is in
      // the pre-Dart layer (engine/native; the Dart side cannot see it no matter how many logs are written).
      //
      // ⚠️ There must be **no `await`** here: any pending await before `runApp()` prevents the app from starting.
      // The APK fingerprint needs one native-channel await, so it is moved to after `runApp()` and written again
      // — see [_logBootFingerprint].
      WebdavDebugLog.log('[boot] main() entered');

      try {
        await PinService.init();
      } catch (e) {
        debugPrint('[Z3nF113] PinService.init failed: $e');
      }
      WebdavDebugLog.log('[boot] pin ok');

      // ⚠️ Keep startup fast: NetworkConnections / CryptAutoEncrypt / RecycleBin
      // can block on Keystore, encryption scans, and recycle-bin cleanup, so they
      // run after runApp in parallel (see [_initDeferredServices]).

      // Load custom font dynamically if configured
      try {
        final customFontPath = PreferencesService.getCustomFontPath();
        if (customFontPath != null && customFontPath.isNotEmpty) {
          final file = File(customFontPath);
          if (file.existsSync()) {
            final loader = FontLoader('CustomFont');
            final bytes = await file.readAsBytes();
            loader.addFont(Future.value(ByteData.sublistView(bytes)));
            await loader.load();
            debugPrint('Successfully loaded custom font at startup');
          }
        }
      } catch (e) {
        debugPrint('Error loading custom font at startup: $e');
      }
      WebdavDebugLog.log('[boot] font ok');

      // Initialization media notification link: use audio_service uniformly (native MediaSessionCompat + MediaStyle notification).
      // audio_service 0.18.18 Universal for all Android versions; notification permissions for Android 13+ are provided by
      // audio_background_handler Dynamically applied by permission_handler when playing for the first time.
      try {
        await AudioService.init(
          builder: () => getAudioHandler(),
          config: const AudioServiceConfig(
            androidNotificationChannelId: 'com.n1g31.z3nf113.audio.v2',
            androidNotificationChannelName: 'Z3nF113 Audio Player',
            // ⚠️ Must point to the resource "Confirm to score APK": AndroidManifest of this project has the application icon
            // Replace with @drawable/ic_launcher_* (multi-icon switching), and build.gradle.kts
            // isShrinkResources = true ⇒ Resources referenced only by the Dart string (AGP invisible) will be clipped,
            // Using 'mipmap/ic_launcher' will be parsed into 0 ⇒ setSmallIcon(0) ⇒ Android 11+ throw
            // 「Invalid notification (no valid small icon)」⇒ The process was killed when playing/switching songs.
            // ic_stat_z3nf113 has been registered in res/raw/keep.xml and is guaranteed not to be laid off.
            androidNotificationIcon: 'drawable/ic_stat_z3nf113',
            androidShowNotificationBadge: true,
            androidStopForegroundOnPause: false,
            // Allow clicking on the empty area of ​​the notification to launch MainActivity to jump to the audio playback page.
            // fork version audio_service when androidNotificationClickStartsActivity: true
            // A valid contentIntent will be automatically generated and null will not be passed in.
            androidNotificationClickStartsActivity: true,
            notificationColor: Color(0xFF6200EE),
          ),
        );
        isAudioServiceInitialized = true;
      } catch (e) {
        isAudioServiceInitialized = false;
        debugPrint('[Z3nF113] Media notification init failed: $e');
      }
      WebdavDebugLog.log('[boot] audio_service ok=$isAudioServiceInitialized');

      WebdavDebugLog.log('[boot] runApp() calling');
      runApp(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => FileManagerProvider()),
            ChangeNotifierProvider(create: (_) => MediaProvider()),
          ],
          child: Z3nF113App(key: appStateKey),
        ),
      );

      StartupGate.instance.armColdStart();

      // Proof that "the interface is really coming together". Combined with the above milestones, we can distinguish "Beng Zai Qi UI Before"
      // And "UI only breaks down when it rises" - these two are completely opposite to the direction to be investigated.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        WebdavDebugLog.log('[boot] first frame rendered');
      });

      // Delayed initialization of services (see the "Startup speedup" note above): start in parallel immediately after runApp,
      // Does not wait or block any rendering path after the first frame.
      unawaited(_initDeferredServices());

      // The installation package fingerprint (the `apk=` line) is moved here: it needs to await a native channel,
      // **Must** come after `runApp()`, see reason in [_logBootFingerprint].
      unawaited(_logBootFingerprint());

      // Crash forensics: Export the evidence of the "last abnormal exit" to a directory easily accessible to the user.
      // In the same way as the fingerprint sentinel, it can only be placed after `runApp()` (to await the native channel).
      unawaited(_checkCrashForensics());

      // Let every dart_error report written in the future come with its own "version + model". The same can only be done in
      // After `runApp()`, see reason [_primeCrashEnvironment].
      unawaited(_primeCrashEnvironment());
    },
    (error, stackTrace) {
      // Capture all unhandled asynchronous errors to prevent release mode from crashing
      debugPrint('[Z3nF113] Unhandled async error: $error\n$stackTrace');
      _logRuntimeError('Async error', error, stackTrace);
      CrashForensicsService.recordError('runZonedGuarded', error, stackTrace);
    },
    // Mirror print/debugPrint into the in-app log viewer. debugPrint routes
    // through print, so this single hook captures both without duplicates.
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) {
        DebugLogService.instance.addAppLine(line);
        parent.print(zone, line);
      },
    ),
  );
}

/// Write runtime exceptions into diagnostic log files (users can export them directly).
///
/// ## Why must it be written to a file instead of just debugPrint
///
/// Framework errors (such as "setState() called during build" "A RenderFlex overflowed",
/// "Cannot be used after dispose"...) **will not kill the process**, what the user sees is "The interface is unresponsive /
/// No change after clicking "", and the log only goes to logcat - the user cannot get logcat, so this kind of error
/// is equivalent to **completely invisible** on a real device.
///
/// The latest phenomenon description is "Odd numbered clicks failed, even numbered clicks succeeded", which is consistent with "The callback was executed but
/// The reconstruction throws an exception and the screen is not updated. Highly consistent. ⇒ The frame error must be made visible.
///
/// Frequency limit: The same type of errors will only be recorded once within 3 seconds to avoid abnormal storms from exploding the log.
final Set<String> _recentErrorKeys = <String>{};
DateTime? _lastRuntimeErrorAt;

void _logRuntimeError(String tag, Object error, StackTrace? stack) {
  try {
    final msg = error.toString();
    final key = '$tag|${msg.length > 120 ? msg.substring(0, 120) : msg}';
    final now = DateTime.now();
    final last = _lastRuntimeErrorAt;
    if (last == null || now.difference(last) >= const Duration(seconds: 3)) {
      _lastRuntimeErrorAt = now;
      _recentErrorKeys.add(key);
      if (_recentErrorKeys.length > 50)
        _recentErrorKeys.remove(_recentErrorKeys.first);
    } else if (_recentErrorKeys.contains(key)) {
      // Similar errors are within the frequency limit window: silence to avoid screen swiping.
      return;
    } else {
      _recentErrorKeys.add(key);
    }
    // Only take the first 6 frames: enough for positioning, but not overwhelming the log.
    final frames = stack == null
        ? ''
        : ' | ${stack.toString().split('\n').take(6).map((s) => s.trim()).join(' <- ')}';
    WebdavDebugLog.logAlways('[exception] $tag: $msg$frames');
  } catch (_) {
    // Diagnosis must not affect the main process
  }
}

/// Startup speed-up: Move the three service initializations that have nothing to do with the first frame rendering but contain slow IO to
/// runApp **executed** (see the "Start Speed ​​Up" comment in main() for the original serial position and reason).
///
/// * [NetworkConnectionsService.init]: Keystore decryption read of secure storage
/// (Connection Credentials Hydration) - Already completed when the connection page opens;
/// * [CryptAutoEncryptService.init]: Automatic encryption switch reading + front desk monitoring service registration
/// + Back-up encrypted scan - the user writes new files in the encrypted directory much later than startup;
/// * [RecycleBinService.init]: Recycle bin metadata reading + expired item file cleaning - pure background maintenance.
///
/// Any failure will not affect the startup of other services and applications (each init itself also has try/catch idempotence).
Future<void> _initDeferredServices() async {
  try {
    await NetworkConnectionsService.init();
  } catch (e) {
    debugPrint('[Z3nF113] NetworkConnectionsService.init failed: $e');
  }
  try {
    await CryptAutoEncryptService.instance.init();
  } catch (e) {
    debugPrint('[Z3nF113] CryptAutoEncryptService.init failed: $e');
  }
  try {
    await RecycleBinService.init();
  } catch (e) {
    debugPrint('[Z3nF113] RecycleBinService.init failed: $e');
  }
  // Clear the APKs left behind by the old version of the in-app update (the update function has been removed; sweep does not throw an exception).
  await UpdateApkCache.sweep();
  WebdavDebugLog.log('[boot] deferred services ok');
}

/// Tighten Flutter's image decoding cache (`ImageCache`) limits.
///
/// Flutter defaults to **100 MB / 1000 images**, which is generous for a file manager:
/// every thumbnail here sets `cacheWidth`/`cacheHeight` explicitly (160 px in lists/grids,
/// 300 px on category pages, 80 px in dual-window mode), and a decoded thumbnail is only
/// about 0.1–0.4 MB. The **byte limit is therefore the real memory guard**; the entry
/// limit only catches floods of tiny images. Full-size images appear only in the viewer
/// and are likewise bounded by the byte limit.
///
/// We use 64 MB / 500 images (2/3 of the default memory and 1/2 of the default entry
/// count) to leave RAM for core features. The entry count is not reduced to 300 because
/// that would evict 160 px thumbnails too early and force repeated decoding when scrolling
/// back through a list: it would save memory at the cost of smoothness.
///
/// If you want to save or loosen more, just change the following two lines; you can observe it in "Developer Options → Memory" on the real machine.
/// Graphics/Images Changes before and after one item. Note that this is the **in-process** decoding cache, and the disk thumbnail
/// The cache (those files managed by `CacheCleanService`) do not affect each other: clearing the disk cache will not release the files here
/// memory quota and vice versa.
void _configureImageCache() {
  final cache = PaintingBinding.instance.imageCache;
  cache.maximumSizeBytes = 64 << 20; // 64 MiB (default 100 MiB)
  cache.maximumSize = 500; // 500 pictures (default 1000)
}

/// Release **all recyclable memory cache** at once and return a live summary that can be directly entered into the log.
///
/// ## Why do we need this function (issue #52 / #53 / #58)
//Common features of the three ANR reports: `RssHwmKb ≈ 1.2 GB`, main thread `state=R` stuck at `libapp.so`
//On the code of Dart in /. This combination of "main isolate occupied + memory high voltage" is the cheapest and cheapest
/// The effective self-rescue action is to spit out the recyclable memory in your hand so that the subsequent allocation will no longer be triggered.
/// Continuous GC. There are three places for recyclable items, which are independent of each other, so they are collected here:
///
/// * `PaintingBinding.imageCache` —— Flutter Decoded bitmap, upper limit 64 MB
/// (see [_configureImageCache]). `clear()` Clear inactive entries,
/// `clearLiveImages()` Even the "being referenced" ones are discarded. It is better to re-decode when the memory is low.
/// * `ThumbnailCache` —— **Bytes** memory of disk thumbnail LRU, upper limit 64 MB
/// (see media_provider.dart).
/// * `ThumbByteCache` —— Category page video thumbnail **byte** LRU, upper limit 12 MB
/// (see services/thumb_byte_cache.dart).
///
/// In all three places, only the memory is cleared and the disk is not moved: the cleared entries are regenerated/read when they are used next time without losing data.
/// The last time system memory pressure was handled. A memory event of the engine may be called back twice in a row.
/// `didHaveMemoryPressure`, shown in the log as a pair of `[mem]`; for the first time, all three caches have been cleared.
/// The following one can neither release memory nor write one more line of noise, so it is merged in 2 seconds.
DateTime? _lastMemoryReliefAt;

String _relieveMemoryPressure(String reason) {
  final cache = PaintingBinding.instance.imageCache;
  final before =
      'img=${(cache.currentSizeBytes / 1048576).toStringAsFixed(1)}MB'
      '/${cache.currentSize} images'
      ' thumb=${(ThumbnailCache.memoryBytes / 1048576).toStringAsFixed(1)}MB'
      ' tile=${(ThumbByteCache.byteSize / 1048576).toStringAsFixed(1)}MB';
  // ⚠️ The number of media index entries must also be typed out (2026-11-27).
  //
  // The real machine log shows: This machine calls back system-low-memory when RSS=258MB.
  // The above three caches are always 0** ⇒ When the system shouts that the memory is tight, we actually release nothing.
  // Where did that 258MB go? First exclude the GPU side (layerCache/pictureCache actual measurement≈0),
  // The biggest remaining suspicion is the media index (mtime/size/video assets/list of each category).
  // They are all Dart objects, many in number but completely invisible before.
  // Type the number, and you can directly determine whether the next log is it - no more guessing.
  String mediaIndex = '';
  try {
    mediaIndex = ' ${MediaProvider.memoryFootprint()}';
  } catch (_) {}
  try {
    cache.clear();
    cache.clearLiveImages();
  } catch (_) {}
  try {
    ThumbnailCache.clearMemory();
  } catch (_) {}
  try {
    ThumbByteCache.clearAll();
  } catch (_) {}
  return '$reason before release: $before$mediaIndex${_processMemoryLine()}';
}

/// Process-level memory usage (RSS + peak RSS).
///
/// ## Why you must bring it
///
//Before / `[mem] system-low-memory` only prints the occupancy of three Dart caches, and these three caches
/// **Often 0** (none of the native Bitmap and Dart main lists are in their caliber). So the log
/// gives a contradictory reading of "the system says the memory is tight, but we occupy nothing", and the truth cannot be determined.
///
/// [ProcessInfo.currentRss] is the resident memory of **the entire process** (including native heap, GPU resources,
/// Flutter engine, Dart heap), maxRss is the historical peak – which is exactly what Android is
/// `onTrimMemory` and what `RssHwmKb` saw in the historical ANR report.
/// With it, in the next round you can tell at a glance "whether the memory is eating the native side or the Dart side."
String _processMemoryLine() {
  var rss = -1;
  var peak = -1;
  try {
    rss = ProcessInfo.currentRss;
    peak = ProcessInfo.maxRss;
  } catch (_) {}
  if (rss < 0) return '';
  return '  RSS=${(rss / 1048576).toStringAsFixed(0)}MB'
      '  peakRSS=${(peak / 1048576).toStringAsFixed(0)}MB';
}

/// Current cache occupancy summary (used as on-site information for the lag watchdog).
String _memoryStatsLine() {
  final cache = PaintingBinding.instance.imageCache;
  return '  life=${WidgetsBinding.instance.lifecycleState?.name ?? '?'}'
      '  img=${(cache.currentSizeBytes / 1048576).toStringAsFixed(1)}MB'
      '/${cache.currentSize} images'
      '  thumb=${(ThumbnailCache.memoryBytes / 1048576).toStringAsFixed(1)}MB'
      '  tile=${(ThumbByteCache.byteSize / 1048576).toStringAsFixed(1)}MB'
      '${_processMemoryLine()}';
}

/// Start the fingerprint sentry: write down "which package this machine is running" + the current AO gear / log switch status.
///
/// ⚠️ **can only be called after `runApp()`**: it takes `await` a native MethodChannel
/// (`buildStamp`). `runApp()` Any waiting before will delay the interface startup. The worst case scenario is that the native side
/// No response, relying on the 3s timeout - equal to waiting in vain for 3 seconds, which is enough to trigger "application unresponsive" on low-end machines.
/// What users see is "Crash/Crash when opening". No matter how useful diagnostic information is, it should not have this ability.
///
/// `apk=` is the installation package fingerprint "version number @ lastUpdateTime": the version number is usually between the two versions of the diagnostic package
/// remains unchanged, **Only lastUpdateTime can prove which package is installed** (2026-09-23 Zeng
/// It is impossible to distinguish between "the old package is installed" and "the code path is not reached" and a round of construction is in vain).
///
/// When the switch is turned off (release), it returns directly, even the original round trip is omitted.
Future<void> _logBootFingerprint() async {
  if (!WebdavDebugLog.enabled) return;
  try {
    WebdavDebugLog.log(
      '[boot] Z3nF113 started  aoMode=${PreferencesService.getAudioOutputMode().key}  '
      'diag=${WebdavDebugLog.enabled}  apk=${await MpvAudioOutputService.buildStamp()}',
    );
  } catch (e) {
    // Diagnostics must not have the ability to block startup
    debugPrint('[Z3nF113] boot fingerprint failed: $e');
  }
}

/// “Environmental fingerprint” for crash forensics: Let each `dart_error_*.txt` header come with its own version and model.
///
/// ## Why it must be supplemented (2026-09-25 Really stepped on)
/// `dart_error_*` Originally only wrote "Device/version see the same directory exit_*.txt", **it has no version number**.
/// So I got 13 reports, but I couldn’t tell whether they came from the official version or a self-built diagnostic package - I could only rely on
//When judging the installation time of / in the same directory as `exit_*`, the judgment happened to be stuck here.
///
/// ## Why is it chosen this way?
/// * Version / Installation time: `MpvAudioOutputService.buildStamp()` Already has "version name @ lastUpdateTime";
/// * Model / System: pubspec has depended on `device_info_plus`;
/// is assembled into a string and **injected** into `CrashForensicsService.setEnvironmentLine` to make that class
/// Keep zero new dependencies - it will be single-tested and run directly on the host. Once its own `import` player service,
/// The entire single test is dragged into `media_kit`.
///
/// ⚠️ **can only be called after `runApp()`**: both sources require `await` (native channel / plugin),
//Any waiting before / `runApp()` may prevent the application from starting. The entire function is wrapped in try/catch,
/// Missing any item will not affect startup - if you can't get it, let the report write "(Unknown)" truthfully.
Future<void> _primeCrashEnvironment() async {
  try {
    final parts = <String>[];
    try {
      parts.add('apk=${await MpvAudioOutputService.buildStamp()}');
    } catch (_) {
      // If one item is missing, one item will be missing, and it will never affect startup.
    }
    try {
      final info = await DeviceInfoPlugin().androidInfo;
      parts.add(
        '${info.manufacturer} ${info.model} · '
        'Android ${info.version.release} (SDK ${info.version.sdkInt})',
      );
    } catch (_) {
      // Non Android / When the plug-in is unavailable, only the version item is left.
    }
    CrashForensicsService.setEnvironmentLine(
      parts.isEmpty ? null : parts.join('  |  '),
    );
  } catch (e) {
    debugPrint('[Z3nF113] crash env prime failed: $e');
  }
}

/// Crash forensics during startup: Mirror the evidence of "last abnormal exit" to a directory that is easily accessible to the user.
///
/// In an environment without adb (such as a cloud computer), this is the only way to get the crash scene: native side use
/// `ApplicationExitInfo` In the earliest stage of `MainActivity.onCreate`, the reason for system recording was related to
/// trace is placed on the disk (see `CrashForensics.kt`), here we are responsible for mirroring it to
/// `/storage/emulated/0/Z3nF113/crash/`, allowing users to remove it using any file manager.
///
/// ⚠️ is the same as [_logBootFingerprint] and can only be called after `runApp()`: await internally
/// One native pass. It serves the **next** crash, and the speed of this startup has nothing to do with it; but it also
/// should not have the ability to be started by dragging, so the entire function is wrapped in try/catch.
///
/// ## Why maintain the "Delivered Ledger"
/// Private archives are authoritative, and public directories are just **mirrors** ⇒ Whatever is lacking in the public directory, make up for it. The side effects are
/// **The user will be resurrected after manual deletion** (2026-09-28 User actual test: "I cleared it and did nothing.
/// After closing the app and opening it again, a bunch of logs appeared, but no crash was found"). so:
/// Ledger (name once delivered) − Current status of public directory = **Deleted by user** ⇒ Tell the original user not to add it again.
Future<void> _checkCrashForensics() async {
  try {
    // ① The current status of the public directory before exporting (must be obtained before adjusting the original, otherwise it will not be possible to distinguish between "originally there" and "just added")
    final before = CrashForensicsService.listAllReports().toSet();
    // ② Delivered ledger (persistent): report names that once appeared in the public directory, including those that were later deleted
    final delivered = PreferencesService.getDeliveredCrashReports();
    // ③ Submitted, now gone ⇒ Deleted by user voluntarily ⇒ Not restored this time
    final suppress = CrashForensicsService.selectSuppressed(delivered, before);
    // ④ Let the native copy be made (the suppress list will be skipped)
    final result = await CrashForensicsService.checkPreviousExit(
      suppress: suppress,
    );
    // ⑤ Ledger = old ledger ∪ Really exists after export; the order **cannot** be reversed with ④
    await PreferencesService.saveDeliveredCrashReports(
      CrashForensicsService.mergeLedger(
        delivered,
        CrashForensicsService.listAllReports(),
      ),
    );
    if (result == null) return;
    WebdavDebugLog.log(
      '[crash] forensics new=${result.newReports} skipped=${result.skipped} '
      'suppressed=${result.suppressed} dir=${result.dir ?? "-"} '
      'error=${result.error ?? "-"}',
    );
    _maybeNotifyCrashReports();
  } catch (e) {
    debugPrint('[Z3nF113] crash forensics failed: $e');
  }
}

/// Criteria for “whether to prompt the user”.
///
/// ## Why don’t you watch `newReports`
/// What the old implementation recognized was "This time **a few new reports** were added to the public directory." This criterion implies an assumption:
/// Once exported, the report will remain in the public directory. And "Automatically clear cache" will `Z3nF113/`
/// The entire subtree (that once contained `crash/`) is deleted, so the **same** crash report will be re-created on every startup
/// Export is treated as "new" every time ⇒ The user is prompted repeatedly infinitely (recurred in actual test on 2026-09-25).
/// The cleaning range has been revised (see [CacheCleanService]), but the criterion itself should not rely on "the file will not be deleted".
///
/// Current criteria:
/// * Only look at the "abnormal exit" reports that **really fall in the public directory** (`exit_*` / `java_crash_*`)
///——The prompt copy says “The report has been saved to Z3nF113/crash”, so it must really exist;
/// Dart Layer non-fatal error (`dart_error_*`) **does not count**, it is a false positive;
/// * Compared with the persistent "already prompted" collection, **the same crash is only prompted once** (now and in the future
/// are not affected by cleaning, manual deletion, reinstallation, etc.).
void _maybeNotifyCrashReports() {
  final exitReports = CrashForensicsService.listExitReports();
  if (exitReports.isEmpty) return;
  final fresh = CrashForensicsService.selectUnnotified(
    exitReports,
    PreferencesService.getNotifiedCrashReports(),
  );
  if (fresh.isEmpty) return;
  _notifyCrashReportSaved(exitReports);
}

/// Prompts the user "Diagnostic report saved". Deliberately very conservative:
/// is delayed until after the animation is started, and if Navigator cannot be obtained, it will be skipped silently——
/// **A failed pop-up prompt must not turn into another crash**.
///
/// [notified] Place the order after successful prompt: If it does not pop up because the navigator cannot be obtained, the next startup will
/// Try again (otherwise "Prompt failed" will become "Never prompt again", but the scene will be lost).
///
/// only prompts that the report has been saved in the local machine `Z3nF113/crash` without any uploading.
void _notifyCrashReportSaved(List<String> notified) {
  Timer(const Duration(milliseconds: 1500), () {
    try {
      final ctx = navigatorKey.currentContext;
      if (ctx == null || !ctx.mounted) return;
      ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(
        SnackBar(content: Text(L10n.of(ctx).crash_report_saved)),
      );
      unawaited(PreferencesService.saveNotifiedCrashReports(notified));
    } catch (_) {
      // Silent: Prompt failure does not affect any functions
    }
  });
}

const _gestureExclusionChannel = MethodChannel(
  'com.n1g31.z3nf113/gesture_exclusion',
);

Future<void> _updateSystemGestureExclusion(
  bool disableLeftBack,
  double width,
  double screenHeight,
  double devicePixelRatio,
) async {
  if (!Platform.isAndroid) return;
  try {
    final List<Map<String, int>> rects = [];
    if (disableLeftBack) {
      // Android enforces a strict vertical limit of 200dp per edge for gesture exclusions.
      // We center a 200dp zone along the left edge of the screen.
      const double exclusionHeight = 200.0;
      final double topDp = (screenHeight - exclusionHeight) / 2.0;

      final left = 0;
      final top = (topDp * devicePixelRatio).toInt();
      final right = (width * devicePixelRatio).toInt();
      final bottom = ((topDp + exclusionHeight) * devicePixelRatio).toInt();
      rects.add({'left': left, 'top': top, 'right': right, 'bottom': bottom});
    }
    await _gestureExclusionChannel.invokeMethod(
      'setSystemGestureExclusionRects',
      {'rects': rects},
    );
  } catch (e) {
    debugPrint('Failed to set system gesture exclusion: $e');
  }
}

class Z3nF113App extends StatefulWidget {
  const Z3nF113App({super.key});

  @override
  State<Z3nF113App> createState() => _Z3nF113AppState();
}

class _Z3nF113AppState extends State<Z3nF113App> with WidgetsBindingObserver {
  ThemeMode _themeMode = ThemeMode.system;
  Locale? _locale = const Locale('en', 'US');
  bool? _hasPermission;

  /// Whether the privacy agreement has been agreed (for the current [kPrivacyPolicyVersion]).
  ///
  /// The field declaration is initialized synchronously (`runApp` before PreferencesService and ensureInitialized).
  /// The old version installed by overwriting does not have this storage key, and the read returns 0 < current version ⇒ First startup after upgrade
  /// The agreement page must be opened once (compliance requirements); after agreeing, the version number is placed on the disk. Daily startup is always true and has zero overhead.
  bool _privacyAccepted =
      PreferencesService.getPrivacyPolicyAcceptedVersion() >=
      kPrivacyPolicyVersion;
  // Start application protection: switch status + whether it is unlocked for this run + whether the switch has been read
  bool _appLockEnabled = false;
  bool _appUnlocked = true;
  bool _appLockChecked = false;
  bool _isPermanentlyDenied = false;
  bool _isMediaOnlyPermission = false;
  bool _isResolvingIntent = false;
  // First startup flag: true when no language is selected, used to delay permission application until language selection is completed
  bool _isFirstLaunch = false;
  // Click to jump in the audio notification bar: monitor AudioService.notificationClicked, open the audio playback page and resume the current playback when clicked
  StreamSubscription<bool>? _audioNotificationClickSub;
  // Anti-shake: Prevent the same notification click event from being processed repeatedly
  bool _isHandlingNotificationClick = false;
  // Cache the last navigation bar hidden switch to avoid MaterialApp.builder on each rebuild (such as keyboard Insets
  // Platform channel setEnabledSystemUIMode is called repeatedly when changing from frame to frame).
  bool? _lastHideNavigationBar;
  // Cache the theme object to avoid rebuilding the entire set of ThemeData every frame when the keyboard Insets changes frame by frame (the builder only gets the navigation bar color).
  ThemeData? _cachedThemeLight;
  ThemeData? _cachedThemeDark;
  // Theme Cache Key: Font | System Font Ready | CJK Fallback Ready | AMOLED | Seed Color.
  // Recalculate only when there is a change (see the note in build: each recalculation = 2 times fromSeed(fidelity) + 4 times ThemeData).
  String? _themeCacheKey;
  // Cache the last SystemUiOverlayStyle to avoid calling the platform channel setSystemUIOverlayStyle every frame.
  SystemUiOverlayStyle? _cachedOverlayStyle;
  String? _lastOverlayKey;
  // Cache the last gesture exclusive area parameters to avoid calling the platform channel (setSystemGestureExclusionRects) every frame.
  String? _lastGestureKey;
  // The context when called up by a third party App for the purpose of "selecting files" (system file selector mode).
  // Before the query is completed, _pickerInfoChecked is false, and the home page remains blank waiting for results.
  SystemFilePickerInfo _pickerInfo = SystemFilePickerInfo.none;
  bool _pickerInfoChecked = false;
  // Selector mode session number: increments each time you enter selector mode and serves as the key of _SystemFilePickerHost.
  // Forces rebuilding of its State (resetting the internal _opened one-time gate, allowing repeated entries into the selector).
  int _pickerSession = 0;
  // Prevent resumed jitter from causing repeated check of picker status.
  bool _pickerInfoRefreshing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initAppLock();
    final hideNav = PreferencesService.getHideNavigationBar();
    if (hideNav) {
      SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.manual,
        overlays: [SystemUiOverlay.top],
      );
    } else {
      SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.manual,
        overlays: SystemUiOverlay.values,
      );
    }
    _lastHideNavigationBar = hideNav;
    SystemChrome.setSystemUIChangeCallback((bool visible) async {
      if (visible) {
        if (PreferencesService.getHideNavigationBar()) {
          await Future.delayed(const Duration(milliseconds: 1500));
          // ⚠️ You **cannot** change the visibility of the system bar when the input method is being displayed: MIUI / HyperOS on
          // The input method itself will also trigger this callback. After 1.5s, it will catch up with the tail of the keyboard pop-up/retract animation.
          // At this time, changing decorView to systemUiVisibility will cause the input method to do an additional
          // The insets are redistributed ⇒ animation "pause". Wait until the keyboard is closed (next callback) before adding it.
          if (PreferencesService.getHideNavigationBar() && !_isImeVisible()) {
            SystemChrome.setEnabledSystemUIMode(
              SystemUiMode.manual,
              overlays: [SystemUiOverlay.top],
            );
          }
        }
      }
    });
    _themeMode = PreferencesService.getThemeMode();
    final savedLocale = PreferencesService.getAppLocale();
    _locale = _localeFromCode(savedLocale);
    _initializeApplication();
    _initAudioNotificationClickListener();
    _loadSystemPickerInfo();
    // When Z3nF113 is already in the background, the selected file will not go away when the third party calls it again onCreate, and it will be automatically pushed by the native device.
    SystemFilePickerService.setIntentHandler(_onSystemPickerIntent);
    // Sharing targets (SEND / VIEW) are the same: background reuse relies on native onNewIntent push + resumed recheck.
    ShareIntentService.setIntentHandler(_onShareIntentPush);
    // Gate → _isResolvingIntent (do not insert update pop-ups during processing of external sharing).
    ShareIntentGate.pending.addListener(_syncShareIntentResolving);
    // UI isolate lag watchdog (issue #52 / #53 / #58 missing forensic dimension).
    // If a lag of ≥2.5 seconds is detected, record a log and spit out the recyclable memory to save yourself;
    // It only runs once in `main()`, and repeated calls have no side effects.
    UiStallWatchdog.start(
      context: _memoryStatsLine,
      // ⚠️ This path previously **discarded the return value**, so "every time it freezes for ≥2.5s, it will be cleared silently"
      // Three caches" is completely invisible in the log - it can only be retrieved from "the next time [mem] prints three
      // The cache is all 0", which is one of the key blind spots that "the cause cannot always be found out".
      // Now write it down and bring the process RSS / Dart Heap occupancy.
      onStall: (stall) {
        final line = _relieveMemoryPressure(
          'ui-stall-${stall.inMilliseconds}ms',
        );
        WebdavDebugLog.logAlways('[stall] jank self-recovery $line');
      },
      // When starting, the life cycle callback is usually not received, and the current state is used as the initial value; subsequent changes are made by
      // didChangeAppLifecycleState Synchronization, the watchdog will completely stop the watch during the background period.
      foreground:
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.paused &&
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.hidden &&
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.detached,
    );
  }

  /// Switch to the "Select File" interface and open a new selector session.
  void _enterPickerMode(SystemFilePickerInfo info) {
    setState(() {
      _pickerInfo = info;
      _pickerInfoChecked = true;
      _pickerSession++;
    });
  }

  /// Native side onNewIntent Actively pushed file selection request (Z3nF113 still in the background, Activity when the instance is alive).
  void _onSystemPickerIntent(SystemFilePickerInfo info) {
    if (!mounted || !info.isPicker || _pickerInfo.isPicker) return;
    _enterPickerMode(info);
  }

  /// Check whether the "System File Selector" is started this time (called by a third party App to select files).
  /// ⚠️ Started in initState but **not await**: any pending await before `runApp()` will let
  /// The interface cannot be opened (see related instructions in main()). Only Future is registered here, and the result is setState when it comes back.
  Future<void> _loadSystemPickerInfo() async {
    try {
      final info = await SystemFilePickerService.getInfo();
      if (!mounted) return;
      // If the native push has already set the status to picker first, this time (it may get none because the channel is not ready)
      // The query must not roll it back - there is a race condition.
      if (_pickerInfo.isPicker && !info.isPicker) return;
      setState(() {
        _pickerInfo = info;
        _pickerInfoChecked = true;
      });
    } catch (e) {
      // This channel is a Android exclusive implementation: desktop version must be MissingPluginException.
      // If the query fails, it must be released according to "non-selector start", otherwise _pickerInfoChecked will always
      // is false, home is always blank Scaffold (the root cause of the blank homepage on the desktop).
      debugPrint(
        '[Z3nF113] loadSystemPickerInfo failed (treated as non-picker): $e',
      );
      if (!mounted) return;
      setState(() => _pickerInfoChecked = true);
    }
  }

  /// Actively check the picker status when returning to the front desk - **This is the "Z3nF113" that was called up by a third party in the background
  /// The main channel** of "Select Files" cannot only rely on native push:
  /// Z3nF113 uses the cache engine of audio_service (FlutterEngineCache /
  /// shouldDestroyEngineWithHost=false). When the background is called up:
  /// - If the Activity instance is still alive and ⇒ leaves onNewIntent, the native will push it actively;
  /// - If Activity has been destroyed by the system, but the process and Dart isolate are still there (very common, the cache engine will
  /// Make the process permanent) ⇒ **Flutter will skip the Dart entry** for cached engine, and Dart will not restart
  //The query in / executed in main()/initState and initState will never happen again; and the reconstructed Activity
  /// goes to onCreate and does not call back onNewIntent ⇒ There is no push.
  /// So every time you return to the front desk, you have to check it again. In any case, you can enter the selector correctly.
  Future<void> _refreshPickerInfoOnResume() async {
    if (!Platform.isAndroid) return; // Android Exclusive channel, skip on desktop
    if (_pickerInfoRefreshing) return;
    _pickerInfoRefreshing = true;
    try {
      final info = await SystemFilePickerService.getInfo();
      if (!mounted || info.isPicker == _pickerInfo.isPicker) return;
      if (info.isPicker) {
        _enterPickerMode(info);
      } else {
        // The native side has been reset (the last round of file selection has ended, this time it is a normal startup) ⇒ You must return to the normal homepage.
        // Under the cache engine, the Dart status will survive across startups. Without this step, "Clicking the desktop icon stops at
        // The dead state of "Selector Host Page".
        setState(() {
          _pickerInfo = SystemFilePickerInfo.none;
          _pickerInfoChecked = true;
        });
      }
    } finally {
      _pickerInfoRefreshing = false;
    }
  }

  /// Whether the input method is being displayed.
  ///
  /// Directly read the real-time insets of [PlatformDispatcher]: This is in the platform callback,
  /// You can neither get reliable BuildContext nor subscribe to MediaQuery just for a single judgment.
  /// (that will cause the entire tree to be rebuilt frame by frame following the keyboard).
  bool _isImeVisible() {
    try {
      for (final view in WidgetsBinding.instance.platformDispatcher.views) {
        if (view.viewInsets.bottom > 0) return true;
      }
    } catch (_) {}
    return false;
  }

  /// Read the "Start Application Protection" switch to determine whether to display the PIN gate during cold start
  Future<void> _initAppLock() async {
    final enabled = await RemoteGuardService.isAppLockEnabled();
    if (!mounted) return;
    setState(() {
      _appLockEnabled = enabled;
      // Protection is not enabled, or this session is unlocked (cold start is not unlocked by default) → decide whether to display the gate
      _appUnlocked = !enabled || RemoteGuardService.isAppUnlocked;
      _appLockChecked = true;
    });
    // The permission check may be completed earlier than here (at that time, it is not known whether to display the gate, and the media has been loaded
    // Suspended); now that the status of the gate is clear, it will be replaced immediately if it is not locked.
    _flushPendingMediaLoad();
  }

  /// Start the callback after the application protection gate is verified: switch to the main interface
  void _onAppUnlocked() {
    RemoteGuardService.unlockApp();
    // Starting from this frame, the main isolate silent period is entered: the input method is being closed (each ROM 250~400ms,
    // It takes longer on Xiaomi/Redmi), during which any full scan or directory exhaustion will crowd out the collapse animation.
    // Media loading and directory initialization will start with `await StartupGate.waitIfSettling()`.
    StartupGate.instance.armAfterUnlock();
    if (mounted) setState(() => _appUnlocked = true);
    _flushPendingMediaLoad();
  }

  /// System low memory callback (Android `onTrimMemory` → Flutter dispatched).
  ///
  /// ## Why it must be implemented (issue #52 / #53 / #58)
  /// This project has not received this callback at all before - the system will give "I can't hold it anymore" when the process is close to the upper limit.
  ///" signal, but the application has been holding on to the 64 MB-bit image cache + dozens of MB thumbnail byte cache.
  /// in your hand until you trigger a continuous GC. Three ANR reports `RssHwmKb ≈ 1.2 GB`, main thread
  /// has been stuck on the Dart code for a long time, which is exactly this form.
  ///
  /// Now when the signal is received, the entire recyclable memory will be spit out (see [_relieveMemoryPressure]):
  /// The cost is that some thumbnails have to be decoded again, and the benefit is to avoid being killed by the system once ANR/.
  @override
  void didHaveMemoryPressure() {
    super.didHaveMemoryPressure();
    final now = DateTime.now();
    final last = _lastMemoryReliefAt;
    if (last != null) {
      final delta = now.difference(last).inMilliseconds;
      if (delta >= 0 && delta < 2000) return;
    }
    _lastMemoryReliefAt = now;
    final summary = _relieveMemoryPressure('system-low-memory');
    WebdavDebugLog.logAlways('[mem] $summary');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The watchdog only times in the foreground: retreat to the background to stop the heartbeat, return to the foreground to reset the baseline, otherwise the entire background period
    // The freezing time will be mistakenly recorded as "UI lag" (a false lag of 15,938,050ms has appeared in the log).
    UiStallWatchdog.setForeground(state == AppLifecycleState.resumed);
    // When switching to the background, synchronize the logs in the buffer to disk: the process may be recycled by the system in the background.
    // An asynchronous throttling window of 300ms will drop the last few lines (which are often the scene).
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      WebdavDebugLog.flushSync();
    }
    if (state == AppLifecycleState.resumed) {
      // The system may reset the system UI style when the application is switched to the background/restored, and the cached style will be re-applied when resuming.
      // (Only called when there is a cache, no per-frame platform channel overhead is introduced).
      if (_cachedOverlayStyle != null) {
        SystemChrome.setSystemUIOverlayStyle(_cachedOverlayStyle!);
      }
      // When the selected file is called up by a third party App, return to the front desk to check again (the cache engine Dart does not restart,
      // Relying only on initState will miss the query, see the _refreshPickerInfoOnResume comment for details).
      unawaited(_refreshPickerInfoOnResume());
      // The sharing target is the same: Activity Rely on this supplementary check when rebuilding (without onNewIntent).
      unawaited(_checkPendingShareIntent());
      // The user may have just installed / and uninstalled the application in the system installer ⇒ The "Installed" status of the installation package will change.
      // Clear the cache so that the list can be re-queried the next time it is built.
      InstallStatusCache.instance.invalidateAll();
    }
    // The first startup (during the language selection process) does not trigger permission checks to avoid conflicts with the language selector;
    // It will also not be triggered if the privacy agreement is not agreed to (compliance order: agreement first).
    if (state == AppLifecycleState.resumed &&
        _hasPermission != true &&
        !_isFirstLaunch &&
        _privacyAccepted) {
      _checkStoragePermission();
    }
  }

  @override
  void dispose() {
    _cancelAutoCleanTimer();
    UiStallWatchdog.stop();
    WidgetsBinding.instance.removeObserver(this);
    ShareIntentGate.pending.removeListener(_syncShareIntentResolving);
    _audioNotificationClickSub?.cancel();
    super.dispose();
  }

  Future<void> _initializeApplication() async {
    // Check if it is first boot (no language selected)
    _isFirstLaunch = !PreferencesService.hasSelectedLanguage();

    if (_isFirstLaunch) {
      // First time launch: Leave _hasPermission = null so the build displays blank Scaffold.
      // Do not set _hasPermission = true to avoid HomeScreen being created and triggered
      // refreshMediaBackground() Accessing the file system without permission causes a crash.
      // The logic is consistent with the original project of NFile: the permission check is asynchronous, and no function page will be displayed before this.
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _showFirstTimeLanguagePicker();
        });
      }
      return;
    }

    // Privacy Policy (refactored on 2026-10-30): The consent page is changed to **Full-screen interception page in the build tree**
    // (PrivacyGateScreen, see description of privacy_policy_dialog.dart) - by home
    // Press [_privacyAccepted] at the top to render directly. The first frame is the protocol page, completely free of
    // "The context of this State is above MaterialApp, and showDialog cannot be obtained.
    // Localizations/Navigator” timing problem (the old implementation of dialog throws an exception → await chain
    // Break → Permission check is never executed ⇒ Overwrite installation user black screen, resumed recheck bypass protocol).
    // **Do not apply for any permissions** before agreeing to the agreement (Compliance order: Agreement first) - Agree callback
    // The permission check is triggered again in [_onPrivacyAccepted].
    if (!_privacyAccepted) return;

    // Non-first startup: Check permissions (_checkStoragePermission has been internally detected by real directory enumeration,
    // To prevent the system from falsely reporting that it is authorized after "clearing data/cache", resulting in misjudgment). After permission confirmation, _checkStoragePermission
    // Cache migration, monitoring and media loading are completed internally, so there is no need to repeat them here.
    await _checkStoragePermission();
  }

  /// Privacy Agreement Agree Callback ([PrivacyGateScreen]): The version number placement has been completed by the component.
  /// Release permission application here (compliance order: agreement first). First time installation (after language selection) with
  /// Overlay installation (old version upgrade) shares the same path.
  void _onPrivacyAccepted() {
    if (!mounted) return;
    setState(() => _privacyAccepted = true);
    if (_hasPermission != true) {
      _checkPermissionAfterLanguageSelection();
    }
  }

  /// Monitor the audio notification bar click event: when the notification is clicked, open the audio playback page and resume the current background playback.
  /// fork version audio_service Push the click event to
  /// `AudioService.notificationClicked` (BehaviorSubject<bool>), becomes true when clicked.
  void _initAudioNotificationClickListener() {
    if (_audioNotificationClickSub != null) return;
    _audioNotificationClickSub = AudioService.notificationClicked
        .distinct()
        .where((clicked) => clicked)
        .listen((_) => _openAudioPlayerFromNotification());
  }

  /// Click from the notification bar to jump to the audio playback page. Reuse the player playing in the background,
  /// Keep the current playback status and progress without interruption.
  Future<void> _openAudioPlayerFromNotification() async {
    if (_isHandlingNotificationClick) return;
    _isHandlingNotificationClick = true;
    try {
      // Delay until the first frame is rendered before jumping to avoid cold start/background recovery when the navigator is not ready yet
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        try {
          final handler = getAudioHandler();
          final item = handler.currentMediaItem;
          final player = handler.currentPlayer;
          if (item == null || player == null) return;

          // ⚠️ When the video is playing in the background (videoSession), mediaItem contains **video**: click on the notification bar
          // The audio playback page must not be opened - then the video player will be used to play the audio, UI and the playback status
          // Completely misaligned (user feedback on same-origin issue on 2026-09-27). The video session is not responding at the moment.
          // "Click the notification bar to return to the video playback page" and then do it after confirmation.
          if (handler.videoSession) return;

          // When the background is restored, the first frame navigator may not be ready yet. Please delay and try again before jumping.
          // Avoid direct return, which will cause you to stop at the "last used page" instead of the now playing page after clicking on the notification.
          var context = navigatorKey.currentContext;
          if (context == null || !context.mounted) {
            await Future.delayed(const Duration(milliseconds: 300));
            context = navigatorKey.currentContext;
          }
          if (context == null || !context.mounted) return;

          // Determine whether the path is remote: remote:// prefix or http(s) streaming URL
          final id = item.id;
          final bool isRemote =
              id.startsWith('remote://') ||
              id.startsWith('http://') ||
              id.startsWith('https://');

          Navigator.of(context, rootNavigator: true).push(
            MaterialPageRoute(
              builder: (_) => AudioPlayerScreen(
                audioPath: id,
                title: item.title,
                artist: item.artist ?? '',
                isRemote: isRemote,
                existingPlayer: player,
              ),
            ),
          );
        } finally {
          // Delay the reset for a while to prevent consecutive clicks from being accidentally filtered.
          await Future.delayed(const Duration(milliseconds: 500));
          _isHandlingNotificationClick = false;
        }
      });
    } catch (_) {
      _isHandlingNotificationClick = false;
    }
  }

  /// Migrate the old Download/ZenFile_Remote cache directory to the new /Z3nF113 directory.
  /// The old directory has been abandoned. The cache files do not need to be retained. Delete the old directory directly.
  /// Execute in isolate to avoid synchronous recursive deletion from blocking the main thread.
  void _migrateOldCacheDir() {
    try {
      final oldDir = Directory('/storage/emulated/0/Download/ZenFile_Remote');
      if (oldDir.existsSync()) {
        Isolate.run(() {
          try {
            oldDir.deleteSync(recursive: true);
          } catch (_) {}
        });
        debugPrint('[Z3nF113] Removed old Download/ZenFile_Remote cache directory');
      }
    } catch (e) {
      debugPrint('[Z3nF113] Failed to remove old cache directory: $e');
    }
  }

  void _showFirstTimeLanguagePicker() {
    final context = navigatorKey.currentContext;
    if (context == null || !context.mounted) return;

    String selectedLocale = 'system';

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return AlertDialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              title: Column(
                children: [
                  Text(
                    L10n.of(ctx).ui_select_language_title,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 18,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Select Language',
                    style: TextStyle(
                      fontSize: 13,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
              content: SizedBox(
                width: double.maxFinite,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        L10n.of(ctx).ui_select_language_desc,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.6,
                          ),
                        ),
                      ),
                      const SizedBox(height: 20),
                      _buildLanguageOption(
                        ctx,
                        'system',
                        L10n.of(ctx).ui_follow_system,
                        'Auto / System',
                        selectedLocale == 'system',
                        (val) {
                          setDialogState(() => selectedLocale = val);
                        },
                      ),
                      const SizedBox(height: 12),
                      _buildLanguageOption(
                        ctx,
                        'en',
                        'English',
                        'English',
                        selectedLocale == 'en',
                        (val) {
                          setDialogState(() => selectedLocale = val);
                        },
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                FilledButton(
                  onPressed: () async {
                    PreferencesService.saveAppLocale(selectedLocale);
                    PreferencesService.setHasSelectedLanguage(true);
                    Navigator.of(ctx).pop();
                    if (mounted) {
                      setState(() {
                        _locale = _localeFromCode(selectedLocale);
                        _isFirstLaunch = false;
                      });
                      // Language selection completed. The privacy agreement blocks the page at the top of home and awaits consent.
                      // ([_privacyAccepted], compliance order: agreement first) - After consent, the
                      // [_onPrivacyAccepted] Trigger permission application, which will not be repeated here.
                    }
                  },
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(double.infinity, 48),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  child: const Text(
                    'Confirm',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  /// After the language selection is completed, check and apply for storage permission.
  /// This method is called after the application is fully launched to the home page to avoid crashes caused by permission pop-ups during the startup process.
  Future<void> _checkPermissionAfterLanguageSelection() async {
    // First mark _isFirstLaunch = false so that didChangeAppLifecycleState can work normally
    _isFirstLaunch = false;

    // Check permissions (_checkStoragePermission was confirmed with a real directory enumeration probe,
    // It will not be mistakenly determined as authorized due to inconsistent permission status after "clearing data/cache").
    // After permission is confirmed, cache migration, monitoring and media loading are completed internally by _checkStoragePermission;
    // When _hasPermission = false, build will display _StoragePermissionShield when there is no permission.
    // The user actively clicks the button to request permission (consistent with the original project NFile interaction).
    await _checkStoragePermission();
  }

  /// Whether the media loading is suspended due to the "Enable Application Protection" gate not passing.
  bool _mediaLoadPending = false;

  /// Load media data after obtaining full permissions.
  ///
  /// ⚠️ When the startup application protection is turned on and it has not been unlocked this time, ** does not start ** media loading:
  /// Full media index (MediaStore Pull + disk cache deserialization + sorting, tens of thousands of large storage devices)
  /// all fall on the main isolate, and the user is entering the unlock password at this moment - the input method pops up / recovered
  /// The animation is only 250~350ms, which is just squeezed out by this batch of work, which is the root cause of "the keyboard freezes as soon as I play it".
  /// is filled once by [_flushPendingMediaLoad] after passing the gate, which feels faster (you have to wait until the homepage is unlocked)
  //It was only built on /, and the cache scanned in advance cannot be used at this time).
  void _loadMediaAfterPermission() {
    if (!_appLockChecked || (_appLockEnabled && !_appUnlocked)) {
      _mediaLoadPending = true;
      return;
    }
    _startMediaLoad();
  }

  void _startMediaLoad() {
    try {
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted) {
        context.read<MediaProvider>().loadMedia();
      }
    } catch (_) {}
  }

  /// Unlock / Make up for the suspended media loading after initialization is completed.
  ///
  /// Here **no longer** uses a fixed 400ms to guess the closing time of IME (actually measured on Xiaomi, it takes longer than 400ms.
  /// The fixed value is either not enough or waiting in vain): the real waiting is given to [StartupGate], which is based on the real
  /// `viewInsets.bottom` Return to zero + minimum waiting for release, each ROM can be adaptive.
  /// is only queued to the next frame here to avoid starting a full scan in the same frame as when `setState` was unlocked.
  /// `HomeScreen.initState` will also be adjusted once `loadMedia` (both entrances will be blocked by gates,
  /// There are also concurrency guards inside the provider, first in, first out).
  void _flushPendingMediaLoad() {
    if (!_mediaLoadPending) return;
    if (!_appLockChecked || (_appLockEnabled && !_appUnlocked)) return;
    _mediaLoadPending = false;
    WidgetsBinding.instance.addPostFrameCallback((_) => _startMediaLoad());
  }

  Widget _buildLanguageOption(
    BuildContext ctx,
    String locale,
    String label,
    String subtitle,
    bool isSelected,
    ValueChanged<String> onTap,
  ) {
    final theme = Theme.of(ctx);
    return InkWell(
      onTap: () => onTap(locale),
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: isSelected
              ? theme.colorScheme.primary.withValues(alpha: 0.1)
              : theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isSelected
                ? theme.colorScheme.primary
                : theme.dividerColor.withValues(alpha: 0.3),
            width: isSelected ? 2 : 1,
          ),
        ),
        child: Row(
          children: [
            Icon(
              isSelected
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
              color: isSelected
                  ? theme.colorScheme.primary
                  : theme.colorScheme.onSurface.withValues(alpha: 0.4),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: isSelected
                          ? FontWeight.w600
                          : FontWeight.w500,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Real detection MANAGE_EXTERNAL_STORAGE Whether it is really available.
  /// The system permission status may be inconsistent with the actual access capability after "Clear Data / Clear Cache"
  /// (isGranted returns true, but the enumeration storage will throw an exception), so use a real directory enumeration to verify,
  /// Avoid misjudgment that it is authorized, resulting in loadDirectory / media scanning crashing when there is no permission.
  Future<bool> _verifyManageStorageAccess() async {
    try {
      final dir = Directory('/storage/emulated/0');
      await dir
          .list(followLinks: false, recursive: false)
          .first
          .timeout(const Duration(seconds: 3));
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _checkStoragePermission() async {
    if (Platform.isAndroid) {
      bool manageStorageGranted = false;
      bool mediaOnlyPermission = false;

      /// manage permission status is granted (optimistic release path) - background enumeration confirmation is still required after release.
      /// See “Optimistic Release” note below.
      bool manageNeedsBackgroundVerify = false;
      try {
        // Consistent with NFile original project: use permission_handler to check permissions.
        // Only trusting isGranted will result in a misjudgment after "Clear Data/Cache" (reported as authorized but actually rejected,
        // (i.e. "Ghost Authorization"), so the real directory enumeration is still required - but the enumeration confirmation** is not critical for startup
        // Synchronous execution** on the path (see "Optimistic Release" note below), only confirmed after release and before media scanning.
        final rawManageGranted =
            await Permission.manageExternalStorage.isGranted;
        if (rawManageGranted) {
          // Startup speedup (2026-10-30): Here **no longer** runs directory enumeration confirmation synchronously (it has to wait for storage
          // FUSE Mount wake-up, cold boot can last for several seconds, which is the root cause of black/white screen after overwriting installation).
          // granted is the first screen of optimistic release; enumeration confirmation has been moved to setState After release, media scan
          // Previously executed (see "Optimistic Release" note below) - Ghost authorization protection remains unchanged.
          manageStorageGranted = true;
          manageNeedsBackgroundVerify = true;
        }

        // Check media permissions
        final standardStorageGranted = await Permission.storage.isGranted;
        bool audioGranted = true;
        try {
          final info = await DeviceInfoPlugin().androidInfo;
          final sdk = info.version.sdkInt;
          if (sdk >= 33) {
            audioGranted = await Permission.audio.isGranted;
          }
        } catch (_) {}

        // Fallback: Part of ROM (such as MIUI) combines "all file management" with traditional storage permissions.
        // Permission.manageExternalStorage.isGranted returns false,
        // However, all files can actually be accessed. Confirm again with real directory enumeration to avoid misjudgment as
        // Stuck in authorization loop with only media permissions.
        if (!manageStorageGranted && standardStorageGranted) {
          manageStorageGranted = await _verifyManageStorageAccess();
          debugPrint(
            '[Z3nF113] MIUI-like storage fallback probe: granted=$manageStorageGranted',
          );
        }

        mediaOnlyPermission =
            !manageStorageGranted && (standardStorageGranted && audioGranted);
      } catch (e) {
        debugPrint('[Z3nF113] Permission check failed: $e');
        manageStorageGranted = false;
        mediaOnlyPermission = false;
      }

      // You must grant the "All File Management" (MANAGE_EXTERNAL_STORAGE) permission to enter the home page.
      // Only media permissions are not enough to pass: Previously, only media permissions were mistakenly allowed to enter directly, resulting in subsequent audio playback
      // Functions that require complete file access crash when there is no permission (the root cause of "only audio crashes after clearing application data").
      // Returns false when full file permissions are missing, rebooted by _StoragePermissionShield(isMediaOnly)
      // The user goes to Settings to grant "All File Management Permissions" - consistent with the first launch behavior.
      //
      // Additional protection: For some ROM (such as ThePaper OS), after "clearing application data", the system still reports
      // MANAGE_EXTERNAL_STORAGE is authorized (permission_handler’s isGranted returns true),
      // However, the actual access is denied (ghost authorization), and only functions such as audio that require complete file access will crash. At this time
      // The permissionSetupDone flag in SharedPreferences has been cleared, so use
      // `manageStorageGranted && setupDone` Force the window to re-pop up and guide the user to settings
      // "Close and reopen all file management permissions" is exactly the same as the first installation behavior.
      final setupDone = PreferencesService.getPermissionSetupDone();
      final hasPermission = manageStorageGranted && setupDone;

      final wasPermissionDenied =
          _hasPermission == false || _hasPermission == null;

      if (mounted) {
        setState(() {
          _hasPermission = hasPermission;
          _isMediaOnlyPermission = mediaOnlyPermission && !manageStorageGranted;
        });
      }

      // Startup speed-up (2026-10-30 "Start with a black/white screen for a few seconds after overwriting installation, switch to the taskbar and return to the taskbar to restore immediately"):
      // The above directory enumeration probe (_verifyManageStorageAccess) is executed during the first millisecond of cold start
      // It can take up to several seconds on a low-end machine to wait for storage FUSE to be mounted and awakened - during this period _hasPermission is still null.
      // The build can only render blank Scaffold (light white screen/dark black screen); after the enumeration is completed, setState is marked dirty.
      // However, the first frame is often not drawn until the user cuts the taskbar - exactly the phenomenon described by users.
      // (The reason why the new installation does not go black is because it directly skips the enumeration and falls to the authorization boot page without authorization.)
      //
      // Therefore, it was changed to **Optimistic Release**: If the manage permission status is granted, the homepage will be displayed first and the enumeration will be confirmed.
      // Moved to after release** and before media scanning** - ghost authorization protection is completely unchanged (failure to confirm will still
      // Pull back the authorization boot page, and media loading will never start without permission), just from "interception before entering the home page"
      // Changed to "correct after entering the homepage".
      if (manageNeedsBackgroundVerify) {
        final verified = await _verifyManageStorageAccess();
        if (!verified) {
          debugPrint(
            '[Z3nF113] Ghost grant detected after entry, reverting to setup screen',
          );
          if (mounted) {
            setState(() {
              _hasPermission = false;
              _isMediaOnlyPermission = false;
            });
          }
          return;
        }
      }

      if (wasPermissionDenied && hasPermission) {
        if (manageStorageGranted) {
          _migrateOldCacheDir();
          _startAutoCleanTimer();
        }
        _checkPendingShareIntent();
        _loadMediaAfterPermission();
      } else if (manageStorageGranted && _isMediaOnlyPermission) {
        // It was previously in the "Media Permissions Only" state (lack of all file permissions), and has now been upgraded to "All File Management" permissions.
        // Media needs to be reloaded - previous media scan was empty due to lack of permissions.
        _migrateOldCacheDir();
        _startAutoCleanTimer();
        _checkPendingShareIntent();
        _loadMediaAfterPermission();
      }
    } else {
      if (mounted) {
        setState(() => _hasPermission = true);
      }
    }
  }

  Future<void> _requestStoragePermission() async {
    if (Platform.isAndroid) {
      try {
        // Consistent with NFile original project: use permission_handler’s request() method
        // Real detection: Prevent the system from falsely reporting that authorization has been granted but actually being rejected, causing subsequent scans to crash.
        final manageStorageGrantedRaw = await Permission.manageExternalStorage
            .request()
            .isGranted;
        bool manageStorageGranted =
            manageStorageGrantedRaw && await _verifyManageStorageAccess();
        bool standardStorageGranted = false;
        bool audioGranted = true;
        try {
          final info = await DeviceInfoPlugin().androidInfo;
          final sdk = info.version.sdkInt;
          if (sdk >= 33) {
            audioGranted = await Permission.audio.request().isGranted;
          } else {
            standardStorageGranted = await Permission.storage
                .request()
                .isGranted;
          }
        } catch (_) {}

        // Fallback: Part of ROM (such as MIUI) merges and manages complete storage access with traditional storage/audio permissions.
        // After request() manageExternalStorage still returns false, but all files can actually be accessed.
        // Confirm again with real directory enumeration to avoid being stuck in the authorization loop due to misjudgment of only media permissions.
        if (!manageStorageGranted && (standardStorageGranted || audioGranted)) {
          manageStorageGranted = await _verifyManageStorageAccess();
          debugPrint(
            '[Z3nF113] MIUI-like storage fallback probe after request: granted=$manageStorageGranted',
          );
        }

        final mediaOnlyPermission =
            !manageStorageGranted && (standardStorageGranted && audioGranted);
        // The "All File Management" permission must be granted before release (see _checkStoragePermission description).
        // After successful authorization, the "permission configuration completed" flag is persisted: clearing the application data will clear the flag.
        // This will cause the pop-up window to boot again the next time you start it (consistent with the first installation).
        if (manageStorageGranted) {
          await PreferencesService.setPermissionSetupDone(true);
        }
        final setupDone = PreferencesService.getPermissionSetupDone();
        final hasPermission = manageStorageGranted && setupDone;

        if (mounted) {
          setState(() {
            _hasPermission = hasPermission;
            _isMediaOnlyPermission =
                mediaOnlyPermission && !manageStorageGranted;
            if (!hasPermission) {
              _isPermanentlyDenied = true;
            }
          });
        }

        if (hasPermission) {
          if (manageStorageGranted) {
            _migrateOldCacheDir();
            _startAutoCleanTimer();
          }
          _checkPendingShareIntent();
          _loadMediaAfterPermission();
        }
      } catch (e) {
        debugPrint('[Z3nF113] Permission request failed: $e');
        if (mounted) {
          setState(() {
            _hasPermission = false;
            _isPermanentlyDenied = true;
            _isMediaOnlyPermission = false;
          });
        }
      }
    } else {
      if (mounted) {
        setState(() => _hasPermission = true);
      }
    }
  }

  /// Open the system’s “All File Access Permissions” settings page.
  /// Use ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION intent to jump directly to a specific page.
  /// instead of the general app settings page.
  Future<void> _openManageExternalStorageSettings() async {
    try {
      const channel = MethodChannel('com.n1g31.z3nf113/permissions');
      await channel.invokeMethod('openManageExternalStorageSettings');
    } catch (_) {
      await openAppSettings();
    }
  }

  /// Supplementary check entrance after the sharing target is ready (replacement of the original receive_sharing_intent observer):
  /// Query the pending URI of the native ShareIntentBridge, and hand them over to [_dispatchShareIntent] if there are any.
  /// Called at two timings: "Permission confirmation completed" and "Return to the foreground (resumed)" (the latter is
  /// Activity is destroyed and rebuilt by the system, and there is no onNewIntent The only path when pushing).
  Future<void> _checkPendingShareIntent() async {
    // ShareIntentBridge is Android exclusive channel: skip directly on desktop.
    // Avoid getPendingUris throwing MissingPluginException into an unhandled asynchronous error.
    if (!Platform.isAndroid) return;
    unawaited(_checkPendingRemoteShortcut());
    final info = await ShareIntentService.getPendingUris();
    if (info == null || !mounted) return;
    await _dispatchShareIntent(info.uris);
  }

  Future<void> _checkPendingRemoteShortcut() async {
    if (!Platform.isAndroid || _hasPermission != true || !mounted) return;
    try {
      const ch = MethodChannel('com.n1g31.z3nf113/remote_shortcut');
      ch.setMethodCallHandler((call) async {
        if (call.method == 'onOpenRemoteShortcut' && call.arguments is Map) {
          await _handleRemoteShortcutPayload(Map<String, dynamic>.from(call.arguments as Map));
        }
      });
      final pending = await ch.invokeMethod<Map<dynamic, dynamic>>('getPendingRemoteShortcut');
      if (pending != null) {
        await ch.invokeMethod('consumePendingRemoteShortcut');
        await _handleRemoteShortcutPayload(Map<String, dynamic>.from(pending));
      }
    } catch (_) {}
  }

  Future<void> _handleRemoteShortcutPayload(Map<String, dynamic> payload) async {
    final map = <String, String>{};
    payload.forEach((k, v) { if (v != null) map[k.toString()] = v.toString(); });
    if (map.isNotEmpty) RemoteShortcutGate.publish(map);
  }

  /// Native onNewIntent Actively pushed sharing request (Z3nF113 still in the background, Activity when the instance is alive).
  void _onShareIntentPush(ShareIntentInfo info) {
    if (!mounted) return;
    unawaited(_dispatchShareIntent(info.uris));
  }

  /// Distribute externally shared files: After consuming the original pending state, throw the **original URI** to
  /// [ShareIntentGate] is processed by the home page (HomeScreen) using its own context after mounting it.
  /// Differences from the old implementation:
  /// · What is passed to native is **original URI** (old implementation receive_sharing_intent has been copied into
  /// cache, files in ordinary directories cannot be avoided); whether to copy or not is determined by the dialog box and on demand;
  /// · Cold start fix: old implementation takes context of navigatorKey (= Navigator itself)
  /// `Navigator.of(ctx)`, NavigatorState cannot be obtained under release, and the processing chain is broken.
  /// popUntil; and during processing, the homepage is changed to the loading page, HomeScreen is uninstalled, and tab is cut /
  /// The positioning channel is invalid at the same time - the performance is "the sharing only stops at the category page". Now to the homepage
  /// Handle it yourself, permission gate / The gate will remain hanging during the application lock period, and it will be consumed as soon as the home page appears.
  Future<void> _dispatchShareIntent(List<String> uris) async {
    if (uris.isEmpty) return;
    // Permission is not ready: Do not consume pending, wait for resumed / to complete the supplementary check before processing.
    if (_hasPermission != true) {
      debugPrint('[Z3nF113] Defer external share: permission not ready yet');
      return;
    }

    await ShareIntentService.consume();
    ShareIntentGate.publish(uris.first);
  }

  /// Gate status → [_isResolvingIntent] (only used for "Do not insert update pop-ups during processing of external sharing").
  void _syncShareIntentResolving() {
    final resolving = ShareIntentGate.pending.value != null;
    if (!mounted || resolving == _isResolvingIntent) return;
    setState(() => _isResolvingIntent = resolving);
  }

  /// Top bar theme button: three-state cycle follow system → light → dark → follow system.
  /// "Follow system" is the default state (for newly installed users `getThemeMode()` the default is system),
  /// You can return to it by clicking continuously in any state.
  void _toggleTheme() {
    setState(() {
      _themeMode = switch (_themeMode) {
        ThemeMode.system => ThemeMode.light,
        ThemeMode.light => ThemeMode.dark,
        ThemeMode.dark => ThemeMode.system,
      };
    });
    PreferencesService.saveThemeMode(_themeMode);
  }

  Locale? _getLocale() => _locale;

  Locale? _localeFromCode(String code) {
    switch (code) {
      case 'system':
        return null; // Follow system language
      default:
        return const Locale('en', 'US');
    }
  }

  void setLocale(String localeCode) {
    setState(() {
      _locale = _localeFromCode(localeCode);
    });
    PreferencesService.saveAppLocale(localeCode);
  }

  @override
  Widget build(BuildContext context) {
    // ⚠️ This **must** be Selector instead of Consumer (2026-11-27 lag fix).
    //
    // There are 185 notifyListeners() in FileManagerProvider, and Consumer would make
    // **Each** notification will rebuild the entire tree MaterialApp - and also recalculate the following two sets of themes.
    // The old writing method requires you to pay 2 times per notification ColorScheme.fromSeed(fidelity) (the most expensive tone in M3
    // Mapping) + 4 times ThemeData construction (getAppTheme and an additional ThemeData built inside
    // Just to get textTheme). On low-end machines, a single notification can eat up one or two frames of budget, and the startup period can be dozens of times.
    // The notification is directly expressed as "very stuck after opening the application", and the pointer event is squeezed into hundreds of IO callbacks.
    // Processed beforehand - what the user sees is "no response after clicking, click again to take effect".
    //
    // MaterialApp This layer only really depends on the following 5 fields; the rest of the provider status is determined by each page
    // Own context.watch / Consumer subscription, the reconstruction scope remains unchanged and the behavior remains unchanged.
    return Selector<
      FileManagerProvider,
      ({
        String accent,
        String font,
        bool systemFontReady,
        bool cjkFallbackReady,
        bool amoled,
        bool hideNavBar,
        bool disableLeftBack,
      })
    >(
      selector: (_, fm) => (
        accent: fm.accentColorOption,
        font: fm.fontFamilyOption,
        systemFontReady: fm.systemFontReady,
        cjkFallbackReady: fm.cjkFallbackReady,
        amoled: fm.amoledMode,
        hideNavBar: fm.hideNavigationBar,
        disableLeftBack: fm.disableLeftBackGesture,
      ),
      builder: (context, sel, _) {
        final currentAccentOption = sel.accent;
        final baseSeedColor = PreferencesService.getSeedColor(
          currentAccentOption,
        );

        // Theme cache: theme/darkTheme of MaterialApp and get the navigation bar from the builder below
        // The colors use the same set of inputs. Here, two sets are calculated at one time and shared internally and externally to avoid notifications every time.
        // Both are recalculated 2 times fromSeed(fidelity) + 4 times ThemeData to construct.
        final themeKey =
            '${sel.font}|${sel.systemFontReady}|${sel.cjkFallbackReady}|${sel.amoled}|${baseSeedColor.toString()}';
        if (_themeCacheKey != themeKey) {
          _themeCacheKey = themeKey;
          _cachedThemeLight = AppTheme.getAppTheme(
            light: true,
            seed: baseSeedColor,
            customScheme: null,
            fontFamily: sel.font,
          );
          _cachedThemeDark = AppTheme.getAppTheme(
            light: false,
            pitchBlack: sel.amoled,
            seed: baseSeedColor,
            customScheme: null,
            fontFamily: sel.font,
          );
        }

        return MaterialApp(
          navigatorKey: navigatorKey,
          title: 'Z3nF113',
          debugShowCheckedModeBanner: false,
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
            L10n.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: L10n.supportedLocales,
          locale: _getLocale(),
          localeResolutionCallback: (locale, supportedLocales) {
            if (locale == null) return const Locale('en', 'US');
            // Prioritize exact matching languageCode + countryCode (such as zh_TW)
            for (final supported in supportedLocales) {
              if (supported.languageCode == locale.languageCode &&
                  supported.countryCode == locale.countryCode) {
                return supported;
              }
            }
            // Fallback: only matches languageCode
            for (final supported in supportedLocales) {
              if (supported.languageCode == locale.languageCode) {
                return supported;
              }
            }
            return const Locale('en', 'US');
          },
          theme: _cachedThemeLight!,
          darkTheme: _cachedThemeDark!,
          themeMode: _themeMode,
          builder: (context, child) {
            final isDark = _themeMode == ThemeMode.system
                ? (MediaQuery.platformBrightnessOf(context) ==
                      Brightness.dark)
                : (_themeMode == ThemeMode.dark);

            // The theme has been calculated in the cache of the previous layer (theme/darkTheme shares the same group as the color taken here)
            // Enter), just select a set according to the current brightness here - no need to repeat the structure.
            final theme = isDark ? _cachedThemeDark! : _cachedThemeLight!;

            final navBarColor = theme.scaffoldBackgroundColor;

            // The navigation bar color is the same as SystemUiOverlayStyle and only changes when the isDark / theme changes;
            // These inputs do not change when the keyboard Insets changes frame by frame, so the platform channel is only called when changing,
            // Avoid frame drops caused by platform channel round-trips of setSystemUIOverlayStyle per frame.
            final overlayKey =
                '${isDark ? "d" : "l"}|${navBarColor.toString()}';
            if (_lastOverlayKey != overlayKey) {
              _lastOverlayKey = overlayKey;
              _cachedOverlayStyle = SystemUiOverlayStyle(
                statusBarColor: Colors.transparent,
                statusBarIconBrightness: isDark
                    ? Brightness.light
                    : Brightness.dark,
                statusBarBrightness: isDark
                    ? Brightness.dark
                    : Brightness.light,
                systemNavigationBarColor: navBarColor,
                systemNavigationBarDividerColor: Colors.transparent,
                systemNavigationBarIconBrightness: isDark
                    ? Brightness.light
                    : Brightness.dark,
                systemNavigationBarContrastEnforced: false,
                systemStatusBarContrastEnforced: false,
              );
              SystemChrome.setSystemUIOverlayStyle(_cachedOverlayStyle!);
            }

            // The platform channel is only called when the switch changes, to avoid calling it every frame when the keyboard Insets changes frame by frame.
            if (_lastHideNavigationBar != sel.hideNavBar) {
              _lastHideNavigationBar = sel.hideNavBar;
              if (sel.hideNavBar) {
                SystemChrome.setEnabledSystemUIMode(
                  SystemUiMode.manual,
                  overlays: [SystemUiOverlay.top],
                );
              } else {
                SystemChrome.setEnabledSystemUIMode(
                  SystemUiMode.manual,
                  overlays: SystemUiOverlay.values,
                );
              }
            }

            final disableLeftBack = sel.disableLeftBack;
            // Value by aspect: rounding MediaQuery.of will subscribe to the entire MediaQueryData,
            // During the keyboard Insets animation, this builder is rerun every frame (although the child is the same
            // Instances, Navigator will not be rebuilt, but there is no need to pay for it).
            final size = MediaQuery.sizeOf(context);
            final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
            // Gesture-exclusive areas only change when switching or screen size changes, keyboard Insets does not change at all during animations;
            // Schedule platform channel calls only when they change, avoiding setSystemGestureExclusionRects every frame.
            final gestureKey =
                '$disableLeftBack|${size.height}|$devicePixelRatio';
            if (_lastGestureKey != gestureKey) {
              _lastGestureKey = gestureKey;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                _updateSystemGestureExclusion(
                  disableLeftBack,
                  40.0,
                  size.height,
                  devicePixelRatio,
                );
              });
            }

            return AnnotatedRegion<SystemUiOverlayStyle>(
              value: _cachedOverlayStyle!,
              // ⚠️ Global relaxation gesture slop (2026-11-28 Round 11).
              //
              // `LongPressGestureRecognizer` of `preAcceptSlopTolerance`
              // Taken from `MediaQuery.gestureSettings`, **Long press the finger before reaching the dead line
              // If the cumulative movement exceeds it, it will be rejected directly ⇒ Long press will never trigger**.
              // Platforms usually only give 8 logical pixels on Android (less than Flutter
              // 18px is still small), it is almost impossible to "press and hold" on low-end machines without moving ⇒
              // **All buttons that support long press will be turned off if long pressed**, but normal click will be normal.
              // (Click does not rely on the timer, it will be triggered when you lift it).
              //
              // See the note in [GestureSlopScope] for details. Place at `MaterialApp.builder`
              // inside because `MediaQuery.fromView` is built on the `View` floor (higher than the entire tree
              // App tree), only here can the whole App be covered.
              child: GestureSlopScope(child: child!),
            );
          },
          // ⚠️ The homepage **cannot** be changed to another page when processing external sharing: HomeScreen Once
          // After uninstalling it, the positioning channel of tab / held by it will be gone, and you can’t go back to it after the sharing is processed.
          // page (history bug: sharing only stops at the category page). Share and go together
          // ShareIntentGate is consumed by the mounted HomeScreen itself.
          home:
              // Privacy agreement interception page (full screen in the build tree, not dialog - see the reason
              // PrivacyGateScreen Document): All subsequent home branches will be released only after approval.
              // ⚠️ When installing for the first time ([_isFirstLaunch]), the language selector is displayed first (dialog is stacked on
              // On the blank page), after selecting the language setState, it is the agreement page after rebuilding - Agreement
              // Copy must be rendered in the language selected by the user.
              (!_isFirstLaunch && !_privacyAccepted
              ? PrivacyGateScreen(onAccepted: _onPrivacyAccepted)
              : (!_pickerInfoChecked ||
                        _hasPermission == null ||
                        !_appLockChecked
                    ? const Scaffold()
                    : (_hasPermission == true
                          ? (_appLockEnabled && !_appUnlocked
                                ? RemoteGuardScreen(
                                    mode: RemoteGuardMode.appLock,
                                    onUnlocked: _onAppUnlocked,
                                  )
                                : (_pickerInfo.isPicker
                                      ? _SystemFilePickerHost(
                                          key: ValueKey(
                                            'picker-session-$_pickerSession',
                                          ),
                                          info: _pickerInfo,
                                        )
                                      : HomeScreen(
                                          toggleTheme: _toggleTheme,
                                          themeMode: _themeMode,
                                        )))
                          : _StoragePermissionShield(
                              onRequestPermission:
                                  _requestStoragePermission,
                              onOpenSettings:
                                  _openManageExternalStorageSettings,
                              isPermanentlyDenied: _isPermanentlyDenied,
                              isMediaOnly: _isMediaOnlyPermission,
                            )))),
        );
      },
    );
  }
}

/// System file selector host page: when called up by a third party App to select files, open Z3nF113 **your own** directly
/// File browser (InternalFilePickerScreen), after the user completes the selection, the result is sent back to the caller.
/// The native side then setResult and finish this page.
///
/// In this way, users can use the complete browsing experience of Z3nF113 when selecting files in QQ, / WeChat, etc. App.
/// instead of the crude “Z3nF113 Storage” list rendered by DocumentsUI in the system selector.
class _SystemFilePickerHost extends StatefulWidget {
  final SystemFilePickerInfo info;

  const _SystemFilePickerHost({super.key, required this.info});

  @override
  State<_SystemFilePickerHost> createState() => _SystemFilePickerHostState();
}

class _SystemFilePickerHostState extends State<_SystemFilePickerHost> {
  bool _opened = false;

  @override
  void initState() {
    super.initState();
    // Wait until the first frame of the homepage is drawn before pushing the selection page to avoid operating Navigator during the build process.
    WidgetsBinding.instance.addPostFrameCallback((_) => _openPicker());
  }

  Future<void> _openPicker() async {
    if (_opened) return;
    _opened = true;
    final provider = context.read<FileManagerProvider>();
    // The selector host does not follow the initialization link on the homepage (provider.init() is only called in DirectoryScreen).
    // At this time storageVolumes there is only the default "internal storage" plugged in during construction ⇒ in the driver selector in the upper right corner
    // Cannot see SD card/U disk. Here we actively refresh the real volume list (failure is not fatal, the selector has a hidden path).
    try {
      await provider.refreshStorageVolumes();
    } catch (e) {
      debugPrint('[file_picker] refreshStorageVolumes failed: $e');
    }
    if (!mounted) return;
    final picked = await InternalFilePickerScreen.show(
      context,
      rootPath: provider.rootPath,
      pickDirectory: false,
    );
    if (!mounted) return;
    if (picked == null || picked.isEmpty) {
      await SystemFilePickerService.cancelPick();
      return;
    }
    // If the caller does not allow multiple selections, only the first one will be returned.
    final paths = widget.info.allowMultiple ? picked : picked.take(1).toList();
    // The native side will end this page whether it is successful or not (successfully returns URI, if failed, press "Cancel").
    await SystemFilePickerService.finishPick(paths);
  }

  @override
  Widget build(BuildContext context) {
    return const Scaffold(body: Center(child: CircularProgressIndicator()));
  }
}

class _StoragePermissionShield extends StatelessWidget {
  final VoidCallback onRequestPermission;
  final VoidCallback onOpenSettings;
  final bool isPermanentlyDenied;
  final bool isMediaOnly;

  const _StoragePermissionShield({
    required this.onRequestPermission,
    required this.onOpenSettings,
    required this.isPermanentlyDenied,
    this.isMediaOnly = false,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32.0),
            child: SingleChildScrollView(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    isMediaOnly ? Broken.document_sketch : Broken.folder_cross,
                    size: 72,
                    color: isMediaOnly
                        ? Theme.of(
                            context,
                          ).colorScheme.primary.withValues(alpha: 0.8)
                        : Theme.of(
                            context,
                          ).colorScheme.error.withValues(alpha: 0.8),
                  ),
                  const SizedBox(height: 24),
                  Text(
                    isMediaOnly
                        ? L10n.of(context).msg_media_only_permission_title
                        : L10n.of(context).msga1b2c3d6,
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    isMediaOnly
                        ? L10n.of(context).msg_media_only_permission_desc
                        : (isPermanentlyDenied
                              ? L10n.of(context).ui_open_settings_desc
                              : L10n.of(context).z3nf113),
                    textAlign: TextAlign.center,
                    style: Theme.of(
                      context,
                    ).textTheme.bodyMedium?.copyWith(color: Colors.grey),
                  ),
                  const SizedBox(height: 32),
                  if (isPermanentlyDenied || isMediaOnly) ...[
                    FilledButton.icon(
                      // When media-only is selected, click "OK" and try again to request + real directory detection and release.
                      // Avoid MIUI etc. ROM when merging traditional storage permissions with all file permissions
                      // When jumping to the settings page, there is a problem with authorization cycle and being unable to enter the application.
                      onPressed: isMediaOnly
                          ? onRequestPermission
                          : onOpenSettings,
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 32,
                          vertical: 16,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                      ),
                      icon: const Icon(Broken.shield_tick),
                      label: Text(
                        L10n.of(context).msg_grant_full_storage_permission,
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ),
                    const SizedBox(height: 12),
                  ] else ...[
                    FilledButton.icon(
                      onPressed: onRequestPermission,
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 32,
                          vertical: 16,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                      ),
                      icon: const Icon(Broken.shield_tick),
                      label: Text(
                        L10n.of(context).msga1b2c3d7,
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextButton.icon(
                      onPressed: onOpenSettings,
                      icon: const Icon(Broken.setting, size: 18),
                      label: Text(L10n.of(context).ui_open_settings),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Automatic cache clearing timer (top-level variable)
Timer? _autoCleanTimer;

/// Start the timer to automatically clean the cache
void startAutoCleanTimer() {
  _autoCleanTimer?.cancel();
  final autoCleanMinutes = PreferencesService.getRemoteCacheAutoCleanMinutes();
  if (autoCleanMinutes <= 0) return; // Automatic cleaning is not enabled

  // Perform a cleanup immediately
  _autoCleanRemoteCache();

  // Start the timer and clean periodically at set intervals
  _autoCleanTimer = Timer.periodic(
    Duration(minutes: autoCleanMinutes),
    (_) => _autoCleanRemoteCache(),
  );
}

/// Internal startup function (called after permission is passed)
void _startAutoCleanTimer() => startAutoCleanTimer();

/// Cancel automatic cleaning timer
void _cancelAutoCleanTimer() {
  _autoCleanTimer?.cancel();
  _autoCleanTimer = null;
}

/// Automatically clean cache (executed in isolate to avoid blocking the main thread).
///
/// Behavior: Clear [CacheCleanService.basePath] Contents except diagnostic data and user data**
/// —— For the reservation list, see [CacheCleanService.preservedNames] (`Backups` / `crash` /
/// `Receive` / `webdav_debug.log`）。
///
/// ⚠️ The previous implementation was "Delete all except `Backups`", which deleted the crash report directory and diagnostic log together.
/// Directly caused the accident of "cannot get report after crash + abnormal exit is repeatedly prompted every time it is started" (2026-09-25,
/// See the class annotation of [CacheCleanService] for details). Cleanup scope **only allowed** in
//Maintenance in / [CacheCleanService.preservedNames], do not write a second judgment here.
///
/// Interval (default 0 = no automatic cleaning) only controls "how often to trigger a full cleanup", and the entire directory will be cleared after triggering
/// clears (rather than filtering by mtime), so it has nothing to do with the interval setting and must take effect.
void _autoCleanRemoteCache() {
  try {
    final autoCleanMinutes =
        PreferencesService.getRemoteCacheAutoCleanMinutes();
    if (autoCleanMinutes <= 0) return; // Automatic cleaning is not enabled ("No automatic cleaning" option)

    final baseDir = Directory(CacheCleanService.basePath);
    if (!baseDir.existsSync()) return;

    // Leave the cleanup to the only implementation; only pass String into the isolate to avoid cross-isolate serialization failure.
    // (Historically, capturing Directory in a closure caused cleanup to fail silently).
    // The result is a line of diagnostic log: How many entries were deleted this time? This is the only place where the evidence can be checked afterwards——
    // The "report disappearing out of thin air" on 2026-09-25 is precisely because the cleanup deleted crash/ silently.
    unawaited(
      CacheCleanService.wipe().then(
        (n) => WebdavDebugLog.log('[cache] auto clean removed=$n entries'),
      ),
    );

    // Record this cleanup time
    PreferencesService.saveRemoteCacheLastCleanTime(
      DateTime.now().millisecondsSinceEpoch,
    );
  } catch (e) {
    debugPrint('Automatic cache cleanup failed: $e');
  }
}
