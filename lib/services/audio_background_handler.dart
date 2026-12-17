import 'dart:async';
import 'dart:io';
import 'package:audio_service/audio_service.dart';
import 'package:media_kit/media_kit.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';
import '../ui/screens/audio_player/audio_artwork_widget.dart';
import '../core/navigator_key.dart';
import '../l10n/generated/app_localizations.dart';
import 'desktop_lyric_controller.dart';
import 'mpv_audio_output_service.dart';
import 'preferences_service.dart';
import 'power_management_service.dart';
import 'webdav_debug_log.dart';

/// Global singleton handler instance
Z3nF113AudioHandler? _audioHandlerInstance;

/// Whether AudioService.init has successfully registered the handler. If it is false, it means that
/// the audio_service framework is not registered and the notification bar cannot be displayed. At
/// this time, the update of playbackState will not reach the system notification layer.
bool isAudioServiceInitialized = false;

/// Returns the global audio handler, creating it lazily if needed.
Z3nF113AudioHandler getAudioHandler() {
  _audioHandlerInstance ??= Z3nF113AudioHandler._();
  return _audioHandlerInstance!;
}

/// Utility to query artwork bytes, cache them locally in a temporary directory, and return the
/// local file [Uri] for the [MediaItem].
Future<Uri?> getArtworkUri(int audioId) async {
  if (audioId <= 0) return null;
  try {
    final tempDir = await getTemporaryDirectory();
    final file = File('${tempDir.path}/artwork_$audioId.png');
    if (await file.exists()) {
      return file.uri;
    }
    final data = await AudioArtworkCache.getArtwork(audioId);
    if (data != null && data.isNotEmpty) {
      await file.writeAsBytes(data);
      return file.uri;
    }
  } catch (e) {
    debugPrint('[Z3nF113] Error getting artwork URI: $e');
  }
  return null;
}

/// Bridges media_kit [Player] to [audio_service] so the OS shows a proper media notification with
/// play / pause / skip controls.
class Z3nF113AudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler {
  Z3nF113AudioHandler._();

  Player? _player;
  final List<StreamSubscription<dynamic>> _subs = [];
  Timer? _positionSaveTimer;

  /// position is the minimum interval (milliseconds) for pushing to the notification bar.
  ///
  /// 🔴 Why throttling is necessary (2026-09-28 v3.2.0 online ANR incident): media_kit's `position`
  /// stream continues to be pushed during playback (especially dense in video mode), and every time
  /// `playbackState.add(...)` the audio_service will go to the MethodChannel to the **native main
  /// thread** to rebuild the entire notification (4 actions + MediaStyle + Binder IPC). 3.2.0 After
  /// letting the video also go through this notification link, not throttling is equivalent to
  /// soaking the main thread in IPC ⇒ User feedback "Z3nF113 does not respond, click "Wait" to
  /// continue using it" (ANR, the main thread utm≈92s, the native stack repeats periodically in
  /// libapp.so). The notification bar progress bar only needs second-level accuracy, and once every
  /// second is enough.
  static const int _positionEmitIntervalMs = 1000;

  /// The timestamp (milliseconds) of the last pushed position, combined with
  /// [_positionEmitIntervalMs] for throttling.
  int _lastPositionEmitMs = 0;

  /// The last playback status that was actually pushed out (**removal**: the notification will not
  /// be rebuilt if the status does not change). ⚠️ Only do reset in [detach] - don't clear it
  /// elsewhere, otherwise the first push after attach will be swallowed by mistake.
  bool? _lastEmittedPlaying;
  Duration? _lastEmittedPosition;

  /// The player currently held by the foreground playback page (originally a global single Boolean
  /// `foregroundHoldsPlayer`).
  ///
  /// ⚠️ Why must **according to the player identity** be recorded instead of the global Boolean of
  /// "does anyone hold any player?": The audio playback page and the video playback page will
  /// overlap (the audio is played in the background and the user opens the video). At this time,
  /// the A page `dispose()` will unconditionally set the global Boolean to false ⇒ **The player
  /// still in use on the B page is misjudged as unowned** ⇒ Recycled ⇒ When returning to the B
  /// page, a native call is use-after-free ⇒ `CRASH_NATIVE`.
  ///
  /// Semantics: non-null ⇔ "The player currently associated with handler is being held by a
  /// foreground page, and neither path **must** dispose it" (1. `stop()`; 2. `attach()` recycles
  /// oldPlayer when changing bindings). From the playback page, `markForegroundHolds(player)` after
  /// attach is successful, and `clearForegroundHolds(player)` when `dispose()` (**with identity**,
  /// only cancel your own registration).
  Player? _foregroundPlayer;

  /// Compatible with the old pronunciation: whether a player is being held by the foreground page.
  bool get foregroundHoldsPlayer => _foregroundPlayer != null;

  /// [p] Is it being held by the foreground play page (criteria before recycling).
  bool isForegroundHeld(Player p) => _foregroundPlayer == p;

  /// Register "This page still holds [p]".
  void markForegroundHolds(Player p) {
    _foregroundPlayer = p;
    WebdavDebugLog.log('[bg] markForegroundHolds(#${identityHashCode(p)})');
  }

  /// Unregister (called when the page is destroyed).
  ///
  /// ⚠️Must have player identity: Only when the registered one is [p], it will be cleared.
  /// Otherwise, "exiting the video page" will clear the "registration of the audio page" together,
  /// and the audio player will become unintentionally recycled.
  void clearForegroundHolds(Player p) {
    if (_foregroundPlayer == p) {
      _foregroundPlayer = null;
      WebdavDebugLog.log('[bg] clearForegroundHolds(#${identityHashCode(p)})');
    }
  }

  /// Retiring/retired players to prevent **repeated dispose** (repeated destruction is also a
  /// source of native crashes).
  final Set<Player> _retiring = {};

  /// Retire the serial queue - "Stop → Destroy" is queued for execution throughout the process to
  /// avoid concurrency with other native calls.
  Future<void> _retireQueue = Future<void>.value();

  /// Gracefully retire a player that is no longer needed.
  ///
  /// ⚠️ Iron rule (this project has been pitted many times, see skills `z3nf113-crash-forensics`
  /// for details): **Never directly `dispose()` to a player that is currently playing/that may
  /// still be called natively. ** `dispose()` will immediately release the mpv native context, and
  /// its AO thread, decoding thread, and MediaCodec may still be running at this moment. Any
  /// pending `setProperty` / `open` will be use-after-free ⇒ SIGSEGV ⇒ `CRASH_NATIVE` after
  /// recovery (the Dart side cannot get the stack, and the crash report only writes "The system
  /// does not provide trace").
  ///
  /// The correct sequence (responsibility of this method): first `stop()` let mpv finish normally,
  /// **await complete**, and then `dispose()`; by the way, let the desktop lyrics controller stop
  /// tracking the player; the whole process is **serial + deduplication**. Returns the tail of the
  /// entire retirement queue: callers who do not need sorting can ignore it (fire-and-forget);
  /// callers who need "old instances die first and new instances are opened" (`stop()` /
  /// [takeOverBackgroundSession]) must await it.
  Future<void> _retirePlayer(Player p, {required String reason}) {
    if (_retiring.contains(p)) {
      WebdavDebugLog.log('[bg] retire($reason, #${identityHashCode(p)}) is already in the queue, skip');
      // ⚠️ Cannot write naked `return;`: this method returns `Future<void>` (**not async**),
      // Naked return report `The return value is missing after 'return'`
      // (return_without_value, compile-level error). Just return to the end of the current queue.
      return _retireQueue;
    }
    _retiring.add(p);
    // ⚠️ Declare invalid first, then queue for destruction: There are multiple
    // The diagnostic task "Read back mpv attributes after delaying N seconds" currently holds the same player, and what they send is
    // Naked native calls. Without first declaring it invalid, these tasks will be called against the released mpv ctx after destruction.
    // `getProperty` ⇒ use-after-free ⇒ CRASH_NATIVE (no stack on Dart side).
    MpvAudioOutputService.abandon(p);
    WebdavDebugLog.log('[bg] retire($reason, #${identityHashCode(p)}) join the queue');
    _retireQueue = _retireQueue.then((_) async {
      try {
        await p.stop();
      } catch (e) {
        debugPrint('[Z3nF113] retire stop failed: $e');
      }
      try {
        DesktopLyricController.instance.stopIfPlayer(p);
      } catch (_) {}
      try {
        await p.dispose();
        WebdavDebugLog.log('[bg] retire($reason, #${identityHashCode(p)}) Destroyed');
      } catch (e) {
        debugPrint('[Z3nF113] retire dispose failed: $e');
      } finally {
        _retiring.remove(p);
      }
    }).catchError((Object e) {
      // Bottom line: No accident can cause the queue to stop in the error state - once it stops in the error state, all subsequent
      // `.then` will not be executed again ⇒ Each player to be retired will never be released (leaked).
      debugPrint('[Z3nF113] retire queue error: $e');
    });
    return _retireQueue;
  }

  /// Whether this background session comes from a **video** player (set by `attach(videoSession:
  /// true)`).
  ///
  /// When the video is playing in the background, the video is placed in `mediaItem` (the video
  /// title must be displayed in the notification bar), but the "Continue Playing" card at the top
  /// of the audio category page also reads `mediaItem`/`currentMediaItem`, so the video playback
  /// record will be displayed (user feedback 2026-09-27). **To read the audio side code of
  /// `currentMediaItem`, you must first look at this flag**, and return to `lastPlayedAudio` when
  /// it is true. Life cycle: assign values according to parameters in `attach()`, reset false in
  /// `detach()` (`attach` internally adjusts `detach()` first, so the assignment must be written
  /// after `detach()`).
  bool videoSession = false;

  /// Currently associated player (can be used to restore the interface when playing in the
  /// background)
  Player? get currentPlayer => _player;

  /// Original song queue snapshot of the audio background session (`_allSongs` from the play page).
  ///
  /// Purpose: When re-entering the play page from "Resume Play" on the notification bar/category
  /// page, the caller cannot get the original play queue - the path on the notification bar only
  /// gives the path to "the current song"; the one on the category page gives the "full audio
  /// list". Therefore, the restored playlist is inconsistent with the queue actually playing in the
  /// background. The next song will jump to a song "outside the playlist", and the user will also
  /// see "the playlist has changed" (user feedback issue #34). Restore based on this snapshot to
  /// ensure that "whatever is in the background is what the list is".
  ///
  /// Life cycle: `attach()` assignment, `detach()` clearing (`attach()` internally adjusts
  /// `detach()` first, so the assignment must be written after it). The video session
  /// (videoSession) does not involve the audio queue and is always null.
  List<SongModel>? audioSongQueue;

  /// The subscript of the current play item in [queue] is synchronized by the play page through
  /// [updateCurrentItem].
  ///
  /// ⚠️ Why not rely on `queue.value.indexOf(mediaItem.value)`: The playback page will overwrite
  /// `mediaItem` with an instance of **with cover artUri** (the cover is retrieved asynchronously),
  /// while `queue` stores the **without artUri** instance of `attach()`. The equality of
  /// `MediaItem` includes artUri ⇒ `indexOf` always returns **-1** ⇒ `skipToNext()` calculates `(-1
  /// + 1) % n = 0` ⇒ jumps back to the first song every time the song is switched in the background
  /// (this is one of the mechanisms of "the next song is a song outside the playlist" in issue
  /// #34).
  int _queueIndex = 0;

  /// The currently playing media item
  MediaItem? get currentMediaItem => mediaItem.value;

  /// Current playback path (from MediaItem.id)
  String? get currentPath => mediaItem.value?.id;

  /// Is there an active player instance?
  bool get hasActivePlayer => _player != null;

  /// Determine whether the specified path is being played in the current player
  bool isPlayingPath(String path) => _player != null && mediaItem.value?.id == path;

  /// The **source path** of this video background session (`VideoPlayerScreen.widget.videoPath`).
  ///
  /// ## Why can’t we just rely on [isPlayingPath] (2026-09-28 real machine accident)
  ///
  /// `attach()` What is written into `mediaItem.id` is the playback address (`_currentStreamUrl??
  /// widget.videoPath`) parsed at that time. And `_currentStreamUrl` for remote/encrypted video is
  /// the local proxy URL** (`http://127.0.0.1:<random port>/...`) exclusive to this session. For local
  /// video, it may also be assigned after starting.
  ///
  /// When the play page **re-enters**, the page's own is used to determine "whether the same video has been played in the background"
  /// `widget.videoPath` - So the "source path" and "previous session URL" are used to determine the equality:
  /// * Reenter before parsing is completed ⇒ Both are `widget.videoPath`, and the judgment is **established** (no repeated attach);
  /// * Reenter after the parsing is completed ⇒ One is `http://127.0.0.1:port/...`, the other is the source path, the judgment is not true**
  /// ⇒ Repeat `attach()` every time you re-enter.
  ///
  /// And `attach()` will regard the old player that is still playing in the background in the
  /// handler as `oldPlayer` to be retired (`stop()` + `dispose()`). Repeatedly entering and exiting
  /// the play page = repeatedly "destroying the player that is still playing + hanging up the new
  /// player that was just created", concurrent with the notification bar MediaSession and the
  /// asynchronous cleanup of the previous page that has not been completed ⇒ `CRASH_NATIVE` (native
  /// crash, no stack, nothing to do with hard/soft decryption). User recurrence: "After turning on
  /// background playback and repeatedly entering and exiting the playback page, it will crash."
  ///
  /// ⇒ Using **source path** as the session identity, the judgment becomes "same source vs same
  /// source", and cross-page instances are stable.
  ///
  /// Life cycle: assign values according to parameters in `attach()`, clear in `detach()` (same as
  /// [videoSession]).
  String? videoSourcePath;

  /// Is "the same video source" playing in the background - [source] propagating the page
  /// `widget.videoPath`.
  ///
  /// Criteria (any percentage will be immediately counted as playing the same video to avoid repeating the link change/retirement chain caused by `attach()`):
  /// 1. [videoSourcePath] equal (stable across page instances, see the field notes);
  /// 2. Fallback to [isPlayingPath]: compatible with the situation where "the source path is exactly equal to the session address"
  /// (Local files and the caller directly use the stream address as the incoming entry of `videoPath`).
  ///
  /// ⚠️ Do not use it to replace [isPlayingPath] on the audio side: audio sessions do not follow
  /// this criterion.
  bool isPlayingSource(String source) {
    if (_player == null) return false;
    if (source.isEmpty) return false;
    if (videoSourcePath != null && videoSourcePath == source) return true;
    return isPlayingPath(source);
  }

  /// Persist the current MediaItem as lastPlayedAudio to ensure that it can still be restored after
  /// switching songs in the background or the interface is destroyed
  void _persistCurrentMediaItem() {
    final item = mediaItem.value;
    if (item != null && item.id.isNotEmpty) {
      PreferencesService.saveLastPlayedAudio(item.id, item.title, item.artist ?? '');
    }
  }

  // ─── Attach / detach ────────────────────────────────────────────────────

  /// Call this whenever you want background mode to start (or restart with a new player / queue).
  ///
  /// [persistAsAudio] Default true: Audio background playback will persist lastPlayedAudio and
  /// playback progress for the audio player to resume next time. Pass false when the video enters
  /// the background to play, to avoid the video path contaminating the "last played" record of the
  /// audio.
  void attach({
    required Player player,
    required List<MediaItem> queue,
    required int currentIndex,
    bool persistAsAudio = true,
    bool videoSession = false,
    List<SongModel>? songQueue,
    /// The **source path** of the video background session (see [videoSourcePath]): used to
    /// determine whether the same video has been played in the background when "repeatedly opening
    /// the same video", to avoid attaching repeatedly every time you re-enter (change binding +
    /// retire the old player that is still playing) - that is the trigger chain that causes the
    /// playback page to crash repeatedly. Only meaningful when [videoSession] is true.
    String? videoSourcePath,
  }) {
    final oldPlayer = _player;
    WebdavDebugLog.log(
      '[bg] attach(new=#${identityHashCode(player)}, '
      'old=${oldPlayer == null ? 'null' : '#${identityHashCode(oldPlayer)}'}, '
      'videoSession=$videoSession, fgHeld=$foregroundHoldsPlayer)',
    );
    // ⚠️ It will only be recycled if "the old player **itself** no longer has a front page to hold it". There are two pitfalls here:
    // 1. The criterion must be based on player identity (`isForegroundHeld`) - "Is anyone holding any
    // player" global Boolean (when multiple playback pages are overlaid, they will be misunderstood by other pages, see `_foregroundPlayer`);
    // 2. Never recycle naked `dispose()` (even if thrown into `Future.microtask`): that is
    // Directly release the native context while mpv's AO/decoding thread is still active, with any pending
    // The concurrency of setProperty / open is SIGSEGV ⇒ CRASH_NATIVE (there is no stack on the Dart side).
    // Follow [_retirePlayer] in unison: stop first and then dispose.
    if (oldPlayer != null && oldPlayer != player) {
      if (isForegroundHeld(oldPlayer)) {
        debugPrint('[Z3nF113] Skip recycling old player: still held by the front page');
        WebdavDebugLog.log('[bg] attach skips recycling: old is still held by the front page');
      } else {
        _retirePlayer(oldPlayer, reason: 'attach-swap');
      }
    }

    detach();
    _player = player;
    // Session ownership (see videoSession field). ⚠️ Must be placed after detach(): detach() will reset it.
    this.videoSession = videoSession;
    // The source path of the video session (see [videoSourcePath]). It must also be written after detach().
    // Only recognize video sessions: always null for audio sessions to avoid audio paths contaminating this criterion.
    this.videoSourcePath = videoSession ? videoSourcePath : null;
    // Original song queue snapshot (audio session only; see audioSongQueue). It must also be written after detach().
    audioSongQueue = (videoSession || songQueue == null || songQueue.isEmpty)
        ? null
        : songQueue;
    // The current subscript is registered synchronously for automatic song switching in the background (see _queueIndex).
    _queueIndex = (currentIndex >= 0 && currentIndex < queue.length)
        ? currentIndex
        : 0;

    // Push the queue
    this.queue.add(queue);
    if (queue.isNotEmpty) {
      mediaItem.add(queue[currentIndex]);
      if (persistAsAudio) {
        _persistCurrentMediaItem();
      }
    }

    // Mirror playing state
    _subs.add(player.stream.playing.listen((playing) {
      _emitPlaybackState(playing: playing);
    }));

    // Mirror position (⚠️ must be throttled, see _positionEmitIntervalMs for the reason:
    // Each push will cause the native main thread to rebuild the entire notification, without throttling it is ANR)
    _subs.add(player.stream.position.listen((pos) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (nowMs - _lastPositionEmitMs < _positionEmitIntervalMs) return;
      _lastPositionEmitMs = nowMs;
      _emitPlaybackState(playing: _player?.state.playing ?? false, position: pos);
    }));

    // Mirror track completion → advance (only when background, otherwise let screen handle it)
    _subs.add(player.stream.completed.listen((completed) {
      if (completed && _onSkipCallback == null) {
        skipToNext();
      }
    }));

    // Directly emit the current playback status and immediately trigger the notification bar display.
    _emitPlaybackState(playing: player.state.playing);

    // The progress is saved regularly during background playback, and the position can be remembered even if the interface is destroyed.
    // (Only audio background mode is enabled, the video does not write audio playback records)
    if (persistAsAudio) {
      _positionSaveTimer?.cancel();
      _positionSaveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        final path = mediaItem.value?.id;
        final pos = _player?.state.position;
        if (path != null && pos != null && pos.inMilliseconds > 1000) {
          PreferencesService.savePlaybackPosition(path, pos.inMilliseconds);
        }
      });
    }

    // ── Apply for notification bar permission (required for Android 13+, otherwise the system will intercept notifications and not display them)──
    unawaited(_requestNotificationPermission());
  }

  /// Apply for notification bar permission (required for Android 13+, otherwise the system will
  /// intercept notifications and not display them). permission_handler will automatically process
  /// according to version: Android 12- will return the granted authorization without popping up the
  /// box, and Android 13+ will only pop up the system authorization box. If the version is low and
  /// has been authorized, it will be skipped directly and will never block the player from
  /// starting.
  Future<void> _requestNotificationPermission() async {
    if (!Platform.isAndroid) return;
    try {
      final status = await Permission.notification.status;
      if (status.isDenied) {
        await Permission.notification.request();
      }
    } catch (e) {
      debugPrint('[Z3nF113] request notification permission failed: $e');
    }
    // Apply to ignore battery optimization + wake lock to prevent background playback from being interrupted by the system
    _ensurePowerManagement();
  }

  /// Ensure power management optimization: Request to ignore battery optimization + apply for wake
  /// lock. Called when playing for the first time without blocking audio startup.
  Future<void> _ensurePowerManagement() async {
    if (!Platform.isAndroid) return;
    try {
      // Check and request battery optimization whitelist
      final ignoring = await PowerManagementService.isIgnoringBatteryOptimizations();
      if (!ignoring && !PreferencesService.getBatteryOptDismissed()) {
        await PowerManagementService.requestIgnoreBatteryOptimizations();
      }
      // Apply for wake lock to keep CPU running
      await PowerManagementService.acquireWakeLock();
    } catch (e) {
      debugPrint('[Z3nF113] power management setup failed: $e');
    }
  }

  void detach() {
    if (_player != null) {
      WebdavDebugLog.log(
        '[bg] detach(#${identityHashCode(_player!)}, videoSession=$videoSession)',
      );
    }
    _positionSaveTimer?.cancel();
    _positionSaveTimer = null;
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    _player = null;
    // End of session: The ownership flag is reset to prevent the next session from inheriting the previous ownership.
    videoSession = false;
    // The video source path is also reset (the next session will be reassigned by attach(); not resetting will cause
    // isPlayingSource misjudged "last video" as still playing)
    videoSourcePath = null;
    // The queue snapshot and subscript are reset together (reassigned by attach() in the next session)
    audioSongQueue = null;
    _queueIndex = 0;
    // The notification push status is reset together - if it is not reset, the "playing / position" will be exactly the same after the next attach.
    // The first push that is the same as the last time will be swallowed by the deduplication logic of _emitPlaybackState ⇒ The notification bar does not appear.
    _lastPositionEmitMs = 0;
    _lastEmittedPlaying = null;
    _lastEmittedPosition = null;
  }

  /// Called when the user starts playing a video: Immediately pause the playing background audio to
  /// avoid mixing the two sounds. Only pausing does not destroy the player, and the original
  /// progress can still be restored when returning to the audio playback page.
  void pauseForVideo() {
    final p = _player;
    if (p != null && p.state.playing) {
      p.pause();
    }
  }

  // ─── AudioHandler overrides ─────────────────────────────────────────────

  @override
  Future<void> play() async {
    await _player?.play();
  }

  @override
  Future<void> pause() async {
    await _player?.pause();
  }

  @override
  Future<void> stop() async {
    _positionSaveTimer?.cancel();
    _positionSaveTimer = null;
    playbackState.add(PlaybackState(
      controls: [],
      playing: false,
      processingState: AudioProcessingState.idle,
    ));

    // Only "completely stopped" will be recycled; when the foreground page still holds the player (the video plays in the background and the play page
    // (Not exited) Only clear the notification, otherwise the object being used by the page will be destroyed ⇒ use-after-free.
    // The same method is used for recycling [_retirePlayer] (stop first and then dispose), never dispose naked.
    final playerToDispose = _player;
    if (playerToDispose != null && !isForegroundHeld(playerToDispose)) {
      // ⚠️ Must await: Only when the old instance is truly stop + disposed, can the new instance be safely opened.
      // "Two mpv instances are alive at the same time" (each holds AudioTrack, independent audio session number,
      // `demuxer-max-bytes=300M` buffer) is the crash site that repeatedly enters and exits the play page.
      // (2026-09-28 real machine log: 3-4 instances coexist during the 3rd-4th entry and exit).
      await _retirePlayer(playerToDispose, reason: 'stop');
    }

    detach();
    await super.stop();
  }

  /// Clears and dismisses the background media notification completely, but keeps the active player
  /// alive for foreground playback.
  void stopNotification() {
    playbackState.add(PlaybackState(
      controls: [],
      playing: false,
      processingState: AudioProcessingState.idle,
    ));
    detach();
  }

  /// Take over the background session: first unbind the current background player from the
  /// notification bar, then retire gracefully, and then return.
  ///
  /// ## Why is it necessary (2026-09-28 On-site conclusion of the real machine crash)
  ///
  /// When the video background playback is on, a new mpv instance will be created when the user
  /// "exits the play page → re-enters". The previous revision was to silently skip attach** when
  /// re-entering (in order not to change bindings and retire). As a result, the background session
  /// was **permanently occupied** by the first instance: it was neither retired nor referenced by
  /// the page, so every time it entered or exited, there was one more surviving mpv instance (each
  /// AudioTrack + audio session number + `demuxer-max-bytes=300M` buffer). The 3-4th entry and exit
  /// in the real machine log resulted in a native crash (`CRASH_NATIVE`, None trace, has nothing to
  /// do with hard solution/soft solution).
  ///
  /// The correct answer is **takeover**: explicitly retire the old session when the new page
  /// enters, ensuring that there is only one instance at any time. Retire [_retirePlayer] (abandon
  /// → stop → dispose, serial deduplication) and can be awaited, so the new instance will not be
  /// concurrent with the destruction of the old instance.
  ///
  /// ⚠️ When the old player is still held by a foreground page ([isForegroundHeld]) **only unbinds
  /// the notification bar and does not retire** - that page will continue to use it to decode and
  /// it will be responsible for releasing it (see `_foregroundPlayer` comment).
  Future<void> takeOverBackgroundSession({required String reason}) async {
    final p = _player;
    if (p == null) return;
    final held = isForegroundHeld(p);
    WebdavDebugLog.log(
      '[bg] takeOver($reason, #${identityHashCode(p)}) is still held by the foreground =$held',
    );
    // Remove the notification bar first (only emit idle + detach, not dispose), and then retire the old instance.
    stopNotification();
    if (held) return;
    await _retirePlayer(p, reason: reason);
  }

  @override
  Future<void> seek(Duration position) async {
    await _player?.seek(position);
    // The new progress will be reflected in the notification bar immediately after dragging, without being affected by position throttling.
    _lastPositionEmitMs = 0;
  }

  @override
  Future<void> skipToNext() async {
    final q = queue.value;
    if (q.isEmpty) return;
    final nextIdx = _advanceIndex(q, 1);
    final nextItem = q[nextIdx];
    _queueIndex = nextIdx;
    mediaItem.add(nextItem);
    _persistCurrentMediaItem();

    if (_onSkipCallback != null) {
      _onSkipCallback?.call(nextIdx);
    } else {
      if (_player != null) {
        await _player!.open(Media(nextItem.id), play: true);
      }
    }
  }

  @override
  Future<void> skipToPrevious() async {
    final q = queue.value;
    if (q.isEmpty) return;
    final prevIdx = _advanceIndex(q, -1);
    final prevItem = q[prevIdx];
    _queueIndex = prevIdx;
    mediaItem.add(prevItem);
    _persistCurrentMediaItem();

    if (_onSkipCallback != null) {
      _onSkipCallback?.call(prevIdx);
    } else {
      if (_player != null) {
        await _player!.open(Media(prevItem.id), play: true);
      }
    }
  }

  /// Calculate the index of "next song/previous song" in the queue ([step] is +1 / -1, loop
  /// modulo).
  ///
  /// Priority is given to [_queueIndex] synchronized with [updateCurrentItem]; only when it goes
  /// out of bounds, or the media item it points to does not match the current playback item (the
  /// playback page has just been rebuilt and has not been synchronized yet), it will return to
  /// **match by id** positioning.
  ///
  /// ⚠️ **Never** use `q.indexOf(mediaItem.value)`: After the playback page gets the cover, it will
  /// overwrite the current item with a new `MediaItem` with `artUri`, and the queue stores an old
  /// instance without `artUri`. `MediaItem` equality includes artUri ⇒ `indexOf` is always -1 ⇒
  /// jump to the first song every time (issue #34).
  int _advanceIndex(List<MediaItem> q, int step) {
    final curId = mediaItem.value?.id;
    var idx = _queueIndex;
    if (idx < 0 || idx >= q.length || (curId != null && q[idx].id != curId)) {
      final found = curId == null ? -1 : q.indexWhere((m) => m.id == curId);
      idx = found >= 0 ? found : 0;
    }
    return (idx + step + q.length) % q.length;
  }

  // ─── Callback for skip (screen must update player) ──────────────────────

  void Function(int index)? _onSkipCallback;

  void setSkipCallback(void Function(int index)? cb) {
    _onSkipCallback = cb;
  }

  /// Update the current media item displayed in the notification.
  ///
  /// [index] is the subscript of the track in the queue - **must be passed**, it is the only
  /// reliable position basis when automatically switching songs in the background (see
  /// [_queueIndex]: cannot rely on `indexOf`, cover update will make `MediaItem` instances
  /// unequal).
  void updateCurrentItem(MediaItem item, {int? index}) {
    if (index != null && index >= 0) {
      _queueIndex = index;
    }
    mediaItem.add(item);
    _persistCurrentMediaItem();
  }

  /// Re-emit the current playback state without re-attaching the player. Used as a safety net when
  /// the first emit may have failed to create the foreground notification (e.g. startForeground
  /// race / permission delay).
  void reattachState() {
    final player = _player;
    if (player != null) {
      _emitPlaybackState(playing: player.state.playing);
    }
  }

  // ─── Private helpers ─────────────────────────────────────────────────────

  void _emitPlaybackState({
    required bool playing,
    Duration? position,
  }) {
    final currentPos = position ?? _player?.state.position ?? Duration.zero;
    // Deduplication: no longer push when playing and position have not changed - every time playbackState.add will be passed
    // MethodChannel to the native main thread to rebuild the notification, the redundant push is the direct source of ANR (no response).
    if (_lastEmittedPlaying == playing && _lastEmittedPosition == currentPos) {
      return;
    }
    _lastEmittedPlaying = playing;
    _lastEmittedPosition = currentPos;
    // The accessibility text of the notification "Stop" button changes with the application language; it falls back to Chinese when the context is not available.
    // Avoid throwing exceptions before runApp/without Navigator.
    final stopLabelCtx = navigatorKey.currentContext;
    playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.skipToPrevious,
          playing ? MediaControl.pause : MediaControl.play,
          MediaControl.skipToNext,
          MediaControl(
            androidIcon: 'drawable/audio_service_stop',
            label: stopLabelCtx == null
                ? 'Close'
                : L10n.of(stopLabelCtx).ui_close,
            action: MediaAction.stop,
          ),
        ],
        systemActions: {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 2],
        processingState: AudioProcessingState.ready,
        playing: playing,
        updatePosition: currentPos,
        bufferedPosition: currentPos,
        speed: _player?.state.rate ?? 1.0,
      ),
    );
  }
}
