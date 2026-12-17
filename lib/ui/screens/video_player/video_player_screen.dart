import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:path/path.dart' as p;
import 'package:z3nf113/core/icon_fonts/broken_icons.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'package:z3nf113/services/preferences_service.dart';
import 'package:z3nf113/services/remote_streaming_service.dart';
import 'package:z3nf113/services/webdav_debug_log.dart';
import 'package:z3nf113/services/network_connections_service.dart';
import 'package:z3nf113/services/subtitle_parser.dart';
import 'package:z3nf113/services/audio_background_handler.dart';
import 'package:z3nf113/services/background_play_permission.dart';
import 'package:z3nf113/services/audio_equalizer_service.dart';
import 'package:z3nf113/services/mpv_audio_output_service.dart';
import 'package:z3nf113/services/media_thumbnail_service.dart';
import 'package:audio_service/audio_service.dart';
import 'package:z3nf113/providers/file_manager_provider.dart';
import 'package:provider/provider.dart';
import '../internal_file_picker_screen.dart';
import '../../navigation/shell_navigator.dart';
import 'video_loading_indicator.dart';
import 'video_seek_indicator.dart';
import 'video_controls_overlay.dart';
import 'vertical_slider_widget.dart';

class VideoPlayerScreen extends StatefulWidget {
  final String videoPath;
  final List<dynamic>? playlist;
  /// The display name corresponding to the playlist (optional). The encrypted file should be passed
  /// in the real decrypted file name, otherwise the list will display the ciphertext name or stream
  /// URL (such as decrypt.mp4?path=...).
  final List<String>? playlistTitles;
  final List<AssetEntity>? assetPlaylist;
  final int? initialIndex;
  final bool isRemote;
  /// Whether to maintain pause on entry. Defaults to true (keeps the old behavior: turn on stop on
  /// first frame/memory progress). The play button on the left side of the "Continue Play"
  /// controller on the category page passes false, and it will play automatically when entering the
  /// scene.
  final bool startPaused;

  const VideoPlayerScreen({
    super.key,
    required this.videoPath,
    this.playlist,
    this.playlistTitles,
    this.assetPlaylist,
    this.initialIndex,
    this.isRemote = false,
    this.startPaused = true,
  });

  @override
  State<VideoPlayerScreen> createState() => _VideoPlayerScreenState();
}

class _VideoPlayerScreenState extends State<VideoPlayerScreen>
    with TickerProviderStateMixin {
  late Player player;
  late VideoController controller;

  late int _currentIndex;
  bool _isResolvingAsset = false;
  String? _currentFilePath;

  bool _controlsVisible = true;
  // The progress bar is permanent: the thin progress bar is retained at the bottom when the control bar is hidden (the player's more menus can be switched and persisted)
  bool _alwaysShowProgress = false;
  bool _isPlaying = false;
  bool _isSeeking = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _sliderValue = 0;
  bool _isFullScreen = false;
  // Whether the user manually locks full screen via the full screen button. After manual locking, the screen will be forced to be horizontal (will not be rotated and exited by the system);
  // The system automatically enters the full-screen mode in landscape mode without locking it, and the full-screen UI will be exited when the phone is turned back to portrait mode.
  bool _userLockedFullScreen = false;
  // The most recent system orientation, used for manual full screen/exit full screen decisions.
  Orientation _currentOrientation = Orientation.portrait;
  bool _isLocked = false;
  // Background play mode: The player is retained after the page exits and continues to be controlled by the notification bar media controller.
  bool _isBackgroundMode = false;
  // Scheduled shutdown
  Timer? _sleepTimer;
  int? _sleepTimerMinutes;
  // Whether it is playing before dragging horizontally to fast forward and rewind (resume playback status after dragging)
  bool _wasPlayingBeforeDrag = false;
  // Black screen automatic soft decryption fallback: "There is sound but no picture" when hard decryption (hwdec=auto-safe) occurs on some models.
  // After the playback starts, if there is no video frame continuously detected, the software will be automatically cut and restarted; the error event will also be triggered when the video is related.
  bool _autoHwdecFallbackDone = false;
  Timer? _blackScreenCheckTimer;
  int _noVideoSeconds = 0;
  // vo compatibility mode: Some models GPU cannot compile spline36/mitchell high-quality shaders, resulting in mpv
  // Video output (vo) fails - the symptom is "black screen with sound", and it has nothing to do with the decoding method (soft decoding and hard decoding also have a black screen,
  // Other players work fine). When set, all video scaling properties use the common bilinear and remain until the end of the session.
  bool _voCompatMode = false;
  // Black screen diagnosis: record the moment when videoParams is empty/non-empty, used to distinguish "decoding failure" from "decoding is successful but output fails"
  bool _lastVideoParamsWasNull = false;
  double _playbackSpeed = 1.0;
  // Audio equalizer (mpv lavfi equalizer service that multiplexes the audio player)
  final AudioEqualizerService _eqService = AudioEqualizerService();
  EqPreset _eqPreset = EqPreset.flat;
  bool _isBuffering = false;
  bool _isWaitingForCache = false;
  Timer? _cacheCheckTimer;

  // Horizontal sliding seek fixed rate: the number of seconds corresponding to one full screen width (regardless of the video duration).
  static const double _fullSwipeSeekSeconds = 90.0;

  // Double-click the left and right areas to fast forward/rewind seconds (refer to NextPlayer, default 10 seconds).
  static const int _doubleTapSeekSeconds = 10;

  // Long press multiplier value (can be customized in the player menu "Gesture Settings", default 2.0).
  double _longPressSpeed = 2.0;
  // Slide up and down on the left side to adjust the brightness (default true: left brightness and right volume, consistent with mainstream players).
  bool _brightnessOnLeft = true;

  // ──Pinch to zoom screen──
  // The current transformation matrix of the video picture (zoom + translation); identity = not scaled.
  Matrix4 _videoTransform = Matrix4.identity();
  // The screen has been zoomed/panned (used to display the "Restore Screen" button when not immersive).
  bool _isVideoZoomed = false;
  // Two-finger pinching is in progress (between the second finger falling and lifting, single-finger seek/volume/brightness routing is blocked).
  bool _pinchActive = false;
  // Focus and base matrix at the start of pinching: scale is accumulated relative to onScaleStart,
  // New matrix = focus translation * scale around starting focus * base matrix.
  Offset _pinchStartFocal = Offset.zero;
  Matrix4 _pinchBaseMatrix = Matrix4.identity();
  // Single-finger drag axial routing: 0 undetermined, 1 horizontal seek, 2 vertical volume/brightness.
  int _singleDragAxis = 0;
  Offset _singleDragStart = Offset.zero;

  // Remote streaming
  String? _currentStreamUrl;

  // Swipes for Volume & Brightness
  double _volume = 0.8; // 0.0 to 1.0
  double _brightness = 1.0; // 0.0 to 1.0
  bool _showVolumeSlider = false;
  bool _showBrightnessSlider = false;
  Timer? _sliderTimer;

  // Sync with system volume: In-app volume slider reflects and controls system media volume
  static const MethodChannel _volumeChannel = MethodChannel('com.n1g31.z3nf113/volume');
  Timer? _volumePollTimer;
  double _volumeBeforeMute = 0.5;

  Timer? _hideTimer;
  late AnimationController _controlsAnimController;
  late Animation<double> _controlsOpacity;

  // Horizontal drag seek
  bool _isHorizontalDragging = false;
  double _dragStartX = 0;
  Duration _dragStartPosition = Duration.zero;
  int _dragSeekDelta = 0;

  // Frame preview during drag
  bool _isPreviewDragging = false;
  Uint8List? _previewImage;
  Timer? _previewDebounceTimer;
  Duration _previewTarget = Duration.zero;

  // Double-tap seek accumulation & animation
  bool _showSeekLeft = false;
  bool _showSeekRight = false;
  Timer? _seekIndicatorTimer;
  int _seekSeconds = 0;

  // Long press 2.0x speed
  bool _isLongPressSpeed = false;
  double _previousSpeed = 1.0;

  // Utilities
  bool _isMuted = false;
  // Playback mode: 0=sequential, 1=list loop, 2=single loop, 3=shuffle
  int _playbackMode = 0;
  bool _isShuffled = false;
  List<int> _shuffleQueue = const [];
  int _shufflePos = 0;
  int _rotationTurns = 0; // 0=0°, 1=90° clockwise, 2=180°, 3=270°
  int _aspectRatioMode = 0; // 0=original ratio, 1=stretch to fill, 2=center, 3=fill screen, 4=16:9, 5=4:3, 6=custom
  double _customAspectRatio = 16 / 9;
  String? _aspectToast;
  Timer? _aspectToastTimer;

  // Subtitle
  bool _subtitleEnabled = false;
  String? _subtitlePath;
  double _subtitleFontSize = 24;
  double _subtitlePosition = 100; // 0=top, 100=bottom
  bool _subtitleNoBackground = false;

  // Audio / Subtitle track selection
  List<AudioTrack> _availableAudioTracks = [];
  List<SubtitleTrack> _availableSubtitleTracks = [];
  AudioTrack _currentAudioTrack = const AudioTrack('auto', null, null);
  SubtitleTrack _currentSubtitleTrack = const SubtitleTrack('auto', null, null);
  StreamSubscription<Tracks>? _tracksSub;
  StreamSubscription<Track>? _trackSub;

  /// Player event subscription (error/playing/position/duration/buffering/completed).
  ///
  /// ⚠️ Must be saved, canceled at `dispose()`, and make `_initListeners()` idempotent:
  /// `_switchHwdec()` (the user manually switches to hard decryption, or the black screen
  /// automatically soft decrypts and falls back) will **rebuild the player and call
  /// `_initListeners()`** again; without removing the old subscription, the callbacks on the old
  /// player will continue to drive the UI of this page in the reconstruction window (the events of
  /// both players hit the same State at the same time), and the old player There is no chance for
  /// these subscriptions to be canceled after retirement. In background playback mode, the player
  /// will not be destroyed even if this page is destroyed. The same applies.
  final List<StreamSubscription<dynamic>> _playerSubs =
      <StreamSubscription<dynamic>>[];

  // Decoding method: true=hard decoding (auto-safe), false=soft decoding (no), persistent storage
  bool _useHardwareDecode = true;

  // ──Soft solution adaptive image quality gear ──────────────────────────────────────────────
  // v1.1.41 and before, the soft solution is fixed and hard-coded skiploopfilter=all (unconditionally turn off deblocking filtering),
  // The low-bitrate video has blocky artifacts all over the screen; at the same time, framedrop never takes effect due to the wrong attribute name (frame-drop).
  // So "muddle" and "not smooth" are both present. Now changed to: Default image quality takes priority, and frames are dropped according to the decoder during runtime.
  // The count automatically degrades step by step, and then automatically increases again after it becomes smooth.
  // 0=Picture quality priority (no filtering + spline36) → 3=Smoothness priority (all filters + bilinear)
  int _swQualityTier = 0;
  Timer? _frameDropWatchTimer;
  int _frameDropCount = 0; // The latest total number of decoder frame losses reported by observeProperty
  int _frameDropBaseline = 0; // Count value at the end of the previous monitoring window
  // The following two are only used for "playback information" diagnosis and **do not participate in degradation decisions**:
  // "Decoding does not lose a frame but is obviously stalled" and "decoding can't keep up" are two completely different kinds of stalls.
  // Just looking at the number of frames dropped by the decoder will judge the former as "very smooth". The two counts are given separately so that they can be distinguished at a glance.
  int _renderDropCount = 0; // frame-drop-count: The number of frames that are too late to be displayed
  int _delayedFrameCount = 0; // vo-delayed-frame-count: The number of frames that are delayed to be displayed
  // These three attribute names are related to the mpv version/rendering backend. When the registration fails, the count will remain at 0**.
  // If there is no distinction between "really 0" and "not collected at all", the "playback information" will report the collection failure as
  // "No frame loss in the whole process" - False green is worse than no report (users report clean, but we conclude that there is no data).
  bool _decDropWatchOk = false;
  bool _renderDropWatchOk = false;
  bool _delayedDropWatchOk = false;
  // Flutter UI frame statistics used in "Playback Information".
  // The video screen adopts Texture (native direct rendering), and its update **does not generate Flutter frame** ⇒ Playing
  // If frames barely increase, it means that the Flutter side is not rendering at all, and the lag must be in the video pipeline; otherwise
  // Too much janky means it is stuck at the Flutter level (control bar animation/subtitle overlay/setState reconstruction).
  // This is currently the only probe that can separate the "video pipeline card" from the "UI layer card".
  int _uiFrameCount = 0;
  int _uiJankyFrames = 0;
  int _uiWorstFrameMs = 0;
  int _cleanWindowsInARow = 0;
  static const Duration _frameDropWindow = Duration(seconds: 2);
  // If the decoder loses frames within a window (2s) and reaches this value, it will be judged as "unable to keep up" and downgraded to one level.
  static const int _frameDropDowngradeThreshold = 6;
  // How many consecutive zero frame loss windows are required to upgrade to the next level (the picture quality will be restored after 20 seconds of complete smoothness to avoid repeated horizontal jumps)
  static const int _cleanWindowsToUpgrade = 10;
  // External subtitles are rendered using Flutter overlay instead, ensuring that the font size/position slider is 100% effective for all formats
  List<SubtitleCue> _externalCues = [];
  int _activeCueIndex = -1;
  StreamSubscription<Duration>? _positionSub;

  // Playback Progress
  Timer? _progressSaveTimer;
  bool _hasRestoredPosition = false;
  /// Whether this session has actually started playing (playing=true appears at least once). Used
  /// for "whether to automatically start playback after resuming progress": startPaused entry
  /// (continue playing card) remains paused, but after the user manually starts playback and cuts
  /// the next episode/ends the automatic broadcast, it will still continue to play; the session
  /// taken over during background playback will also receive playing=true the moment the listener
  /// hangs up, which is also correct.
  bool _everPlayed = false;

  // Dynamic playlist (auto-built from directory when widget.playlist is empty)
  List<dynamic>? _resolvedPlaylist;

  @override
  void initState() {
    super.initState();
    // Flutter UI frame statistics of "playback information" (see _onFrameTimings); removed in pairs in dispose.
    SchedulerBinding.instance.addTimingsCallback(_onFrameTimings);
    _currentIndex = widget.initialIndex ?? 0;
    _customAspectRatio = PreferencesService.getVideoCustomAspectRatio();
    _subtitleFontSize = PreferencesService.getSubtitleFontSize();
    _subtitlePosition = PreferencesService.getSubtitlePosition();
    _subtitleNoBackground = PreferencesService.getSubtitleNoBackground();
    _useHardwareDecode = PreferencesService.getUseHardwareDecode();
    _alwaysShowProgress = PreferencesService.getVideoProgressAlwaysShow();
    _playbackSpeed = PreferencesService.getVideoPlaybackSpeed();
    _longPressSpeed = PreferencesService.getVideoLongPressSpeed();
    _brightnessOnLeft = PreferencesService.getVideoBrightnessOnLeft();
    _volume = PreferencesService.getVideoVolume();
    _isBackgroundMode = PreferencesService.getVideoBackgroundMode();
    if (_isBackgroundMode) {
      // Remembered background playback preferences (switch status has been persisted): hang the player to the notification bar media after the first frame
      // Controller, continue playing in the background after leaving the page.
      // ⚠️ Here **must not automatically pop the play page**: the old implementation adjusts `_startBackgroundMode()`,
      // And it contains `Navigator.pop` + "Entered background playback" prompt ⇒ As long as the background is opened once
      // Play (the preference is persisted to true and there is no place where false is written in the whole library), then open **any**
      // The video will immediately exit the play page, the screen will not appear at all, and the user will only see a prompt.
      // When the same video is already attached (returning from the notification bar/opening the same video repeatedly), the attachment will not be repeated.
      // ⚠️ Here is **pure attach**, **no application for permissions and no diagnosis**: the preference is sticky and the user has opened it once
      // After playing in the background, every time you open a video, you will enter here; if you go to `_startBackgroundMode()`,
      // Every time the video is opened, the system notification permission box will pop up (interrupting the scene just started and making the Activity repeat
      // Cut front and back). The permission prompt is only given when the user **actively** clicks "Background Play"
      // （`_toggleBackgroundMode` → `_startBackgroundMode`）。
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        final handler = getAudioHandler();
        final source = widget.videoPath;
        if (source.isEmpty) return;
        // ① Idempotent: **This player on this page is already on the notification bar** (`diagnose.onReattach`,
        // `_switchHwdec` Internal re-hangs after reconstruction will come here again) ⇒ Return directly.
        // The criterion is the identity of the player on this page, instead of guessing "whether the source path is being broadcast": the latter is
        // Different results before/after stream address resolution (remote/encrypted video becomes proxy URL with random port).
        if (identical(handler.currentPlayer, player) && handler.videoSession)
          return;
        // ② The **takeover and decommissioning** of the old background session has been completed at the beginning of the startup process (see initState
        // "Take over the background video session" comment), the only thing left here is "hang up the player of this page".
        // ⚠️ It must not be changed to "silently skip attach when it finds that there is a session in the background" like the previous version: that would make
        // The first instance is permanently occupied, and one more surviving mpv instance is added every time it enters and exits. The 3rd to 4th times are
        // `CRASH_NATIVE` (2026-09-28 real machine log, both hard and soft solutions are reproduced).
        WebdavDebugLog.log('[vp] postFrame automatically attaches background playback (prefer stickiness)');
        // ⚠️ Required `silent: true`: This is an automatic mount of "preference stickiness", **not** initiated by the user
        // Playing in the background, "Playing in the background" will change to "Playing every time you re-enter the play page"
        // (User feedback 2026-09-28). Consistent with `_switchHwdec` internal rehang after rebuild.
        await _attachToBackgroundHandler(silent: true);
      });
    }

    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeRight,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.portraitUp,
    ]);

    _controlsAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 250),
    );
    _controlsOpacity = CurvedAnimation(
      parent: _controlsAnimController,
      curve: Curves.easeInOut,
    );
    _controlsAnimController.value = 1.0;

    // Soft decoding mode uses a larger buffer to reduce lag in high bit rate videos
    const bufferSize = 64 * 1024 * 1024;
    player = Player(
      configuration: const PlayerConfiguration(
        ready: null,
        logLevel: MPVLogLevel.warn,
        bufferSize: bufferSize,
      ),
    );
    MpvAudioOutputService.notePlayerCreated(player, 'video-init');
    controller = VideoController(
      player,
      configuration: VideoControllerConfiguration(
        // Hard decoding=auto-safe, soft decoding=no (pure CPU decoding, compatible with some models with hard decoding black screen/distorted screen)
        hwdec: _useHardwareDecode ? 'auto-safe' : 'no',
      ),
    );
    // The internal volume of the player is fixed at the maximum and is uniformly controlled by the system volume (consistent with switching the decoding path)
    player.setVolume(100.0);
    // ⚠️ Enter the play page **Never write back the system volume** (issue #41): The old logic here is to change the "last memory volume"
    // Write it back to the system (default 1.0=maximum), so after the user turns down/mute the phone, the volume will be pushed back to full volume as soon as it is played;
    // And `setStreamVolume` changed the **global media volume**, and the audio played later also became full volume.
    // Correct approach: read only the system volume as the initial value (complete with `_syncVolumeFromSystem` below),
    // Only writes the system volume when the user drags the in-app slider/tap mute.

    // Troubleshoot remote (WebDAV/OpenList 302, local agent) playback failure: record libmpv error events.
    // It has the same origin as webdav_debug.log, and the release package can also be checked; after the troubleshooting is completed, it will be followed by WebdavDebugLog
    // The main switch is turned off together.
    // ⚠️ The two error / playing monitors have been moved to `_initListeners()` for unified management (see call below):
    // They all belong to "player event subscription" and must be canceled like position/duration, etc., otherwise
    // Every time `_switchHwdec()` rebuilds the player, it leaves behind an old subscription that can never be canceled. Fix one by the way
    // Existing gap - the original error only hangs for the first time `initState`, and the error occurs in the new player after soft decoding and reconstruction
    // is no longer logged, and `_maybeAutoFallbackOnError` will never fire again.

    // Override media_kit hardcoded network-timeout=5s.
    // SMB/FTP/SFTP It may take 5-10s to establish connection + authentication, and a 5s timeout will cause libmpv
    // Abort playback before data arrives. Set to 60s to give the local agent enough time to initiate the download.
    // Must complete before _startPlayback, otherwise playback has already started reading the timeout value.
    _initListeners();
    _initTrackListeners();
    () async {
      // Take over the background video session: When **other** player is still hanging in the background, retire it first and then configure/start this page.
      // Player - ensure that there is only one mpv instance in the process when this page `open()` is displayed.
      // ⚠️ Timing is important: put it here (before `configureBeforeOpen`) instead of postFrame,
      // It’s because the real machine crash occurred in/shortly after `open()` (2026-09-28 log: `open()`
      // Crash in 0.25s, no logs). The old implementation allowed the background session to permanently occupy the first instance (without retiring it
      // No one quoted), there is one more surviving instance for each entry and exit, the 3-4th time is `CRASH_NATIVE`.
      if (_isBackgroundMode) {
        final h = getAudioHandler();
        if (h.videoSession && !identical(h.currentPlayer, player)) {
          WebdavDebugLog.log(
            '[vp] enters the scene to take over the background video session (same=${h.isPlayingSource(widget.videoPath)})',
          );
          await h.takeOverBackgroundSession(reason: 'video-takeover');
        }
      }
      try {
        final platform = player.platform;
      if (platform is NativePlayer) {
        // Audio output (AO candidate chain + audio session id) configuration: must be completed before open,
        // mpv only reads these options when initializing the audio output chain; see the in-service comments for gear semantics.
        //
        // ⚠️ Dynamic gear decision-making (see `_resolveVideoAoMode`, issue #102):
        // Force OpenSL ES when background music (audiotrack) is alive - circumventing ao_audiotrack
        // Shared JNI cached refcount race (2026-09-28 tombstone
        // "JNI DETECTED ERROR: mid == null"); otherwise follow the user position
        // (Default Auto = audiotrack takes precedence). Android 14+ some new models
        // opensles link is successfully established but muted, `opensles,audiotrack` candidate chain cannot save itself
        // (mpv treats opensles as "successful" and does not fall back), audiotrack takes priority to make sound.
        // Price: When watching videos with music playing in the background, sound effects software (RootlessJamesDSP class)
        // It does not take effect on the video page (opensles cannot broadcast the session number).
        await MpvAudioOutputService.configureBeforeOpen(
          player,
          mode: _resolveVideoAoMode(),
          tag: 'video',
        );
        await platform.setProperty('network-timeout', '60');
        // Remote (including local proxy 127.0.0.1) playback: amplify cache and demultiplex buffer, absorb proxy feed stream
        // Pulsed dithering makes SFTP/FTP/SMB as smooth as a WebDAV direct connection. Previously these were only available in soft mode
        // After setting, the demuxer buffer under hard solution (default) is extremely small, and the slight jitter of the agent will cause libmpv buffering.
        // Exhausted and periodically stuck. WebDAV direct connection does not go through the Dart proxy and is not affected.
        //
        // ⚠️ Only takes effect on remote/proxy sources. `demuxer-max-bytes` Not "reserved" but mpv **Really
        // It will eat up the maximum memory limit: local files do not require 60s of pre-reading, and unconditionally raising it to 300M will only cause
        // The native side RSS tops out at several hundred MB, and models with small memory are slowed down by the system and become even more laggy. Local here is written explicitly as
        // The same value as media_kit's bufferSize (64M) - so regardless of its share with media_kit itself
        // The writing order of the default attributes is determined by which one is written first and which one is last. The local size is stable at 64M, and there is no "whoever writes last will take effect".
        if (_isRemoteSource) {
          await platform.setProperty('cache-secs', '60');
          await platform.setProperty('demuxer-max-bytes', '300M');
          await platform.setProperty('demuxer-readahead-secs', '60');
        } else {
          await platform.setProperty('demuxer-max-bytes', '64M');
          await platform.setProperty('demuxer-readahead-secs', '20');
        }
        // Note: Do not set sub-ass-override on initialization, otherwise it will break VOBSub bitmap subtitle rendering
        // sub-ass-override is only applied when loading ASS/SSA subtitles (see _applySubtitle)
        await platform.setProperty('sub-font-size', _subtitleFontSize.round().toString());
        await platform.setProperty('sub-pos', _subtitlePosition.round().toString());
        await _applySubtitleBackgroundProps(platform);
        // The soft decoding mode enables "image quality priority + adaptive degradation"; the hard decoding mode only improves the output scaling quality
        if (!_useHardwareDecode) {
          await _applySoftwareDecodeOptimizations(platform);
        } else {
          await _applyVideoOutputQuality(platform, highQuality: true);
          // The hard solution also hangs frame drop observation (does not participate in degradation, see _onFrameDropWindow):
          // Feedback such as "stuck" cannot be sorted out without quantitative numbers. This item is the only source of evidence.
          await _startFrameDropWatch(platform);
        }
        // Audio equalizer: bind to the current mpv native player and restore the last used preset
        try {
          await _eqService.attach(platform);
          final savedEq = PreferencesService.getAudioEqPreset();
          _eqPreset = EqPresetExtension.fromKey(savedEq);
          await _eqService.applyPreset(_eqPreset);
        } catch (eqErr) {
          debugPrint('Video equalizer initialization failed: $eqErr');
        }
      }
      } catch (e) {
        debugPrint('Failed to set network-timeout: $e');
      }
      // Collect audio output diagnosis after starting broadcast (read back the actual effective AO + reproduce RJ's hanging sound effect self-test)
      // Only generated when diagnostic logging is enabled, otherwise zero overhead.
      MpvAudioOutputService.schedulePlaybackDiagnostics(player, 'video');
      _startPlayback();
      _resolvePlaylist();
    }();
    // With the system volume as the single source, the internal volume of the player is fixed at the maximum to avoid double scaling.
    // When entering the scene, the first alignment is silent (the volume bar is not played), and the system volume is not changed (issue #41).
    _syncVolumeFromSystem(setPlayerVolume: true, showIndicator: false);
    _startVolumePolling();
    _startHideTimer();

    // Sync initial system orientation -> full screen state.
    // If the user opens the video from landscape mode (or the system is already in automatic landscape mode), the user should immediately enter the full-screen player UI.
    // Avoid the misaligned look and feel of "vertical UI being rotated to horizontal screen".
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final orientation = MediaQuery.of(context).orientation;
      _syncFullScreenWithOrientation(orientation);
    });
  }

  /// Automatically synchronizes full-screen status when system orientation changes.
  /// rule:
  /// - The system enters horizontal screen -> automatically enters full screen (immersion + controls are laid out in horizontal screen), making "auto-rotation" equivalent to "full-screen playback".
  /// - The system returns to portrait screen -> Exit the full-screen UI (unless the user manually locks the full screen, it will remain in this case).
  /// Note: The system-driven full screen does not lock the orientation (maintaining permission for landscape and portrait screens), so turning the phone back to portrait screen can exit full screen;
  /// Only when the user manually clicks full screen will the horizontal screen be locked.
  void _syncFullScreenWithOrientation(Orientation orientation) {
    // System orientation changes are ignored (remains locked) when the user manually locks full screen.
    if (_userLockedFullScreen) return;

    final target = orientation == Orientation.landscape;
    if (target == _isFullScreen) return;

    _isFullScreen = target;
    // Only switches the system UI immersion state without locking the orientation (the orientation is still controlled by the system's automatic rotation).
    if (target) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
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
    }
    if (mounted) setState(() {});
  }

  /// Is the current video source a "remote/local streaming proxy"?
  ///
  /// This criterion is only used for **performance trade-offs** (whether to enable large buffering
  /// and which source to display in the playback information). It does not participate in any
  /// functional branches, so it can be judged by the path prefix.
  bool get _isRemoteSource {
    final path = widget.videoPath;
    return widget.isRemote ||
        path.startsWith('http://') ||
        path.startsWith('https://') ||
        path.startsWith('remote://');
  }

  /// Source type in "Playback Information": When users report freezing, this line determines the
  /// direction of investigation.
  String get _sourceKind {
    final path = widget.videoPath;
    if (path.startsWith('http://127.0.0.1') ||
        path.startsWith('http://localhost')) {
      return 'stream-proxy(127.0.0.1)';
    }
    if (path.startsWith('http://') || path.startsWith('https://')) {
      return 'http';
    }
    if (path.startsWith('remote://')) return 'remote';
    return 'local';
  }

  void _startPlayback() async {
    // Pause remote thumbnail queue: remote video streaming and thumbnail downloading share the same network bandwidth,
    // Downloading thumbnails while playing is one of the main causes of remote video freezes. Here, the bandwidth is given priority to the playback stream.
    MediaThumbnailService.beginPlayback();
    // When the video starts playing, immediately pause the background audio to avoid mixing the two sounds together.
    try {
      getAudioHandler().pauseForVideo();
    } catch (_) {}
    if (!widget.videoPath.startsWith('http://') &&
        !widget.videoPath.startsWith('https://') &&
        !widget.videoPath.startsWith('remote://')) {
      _currentFilePath = widget.videoPath;
    }
    if (_currentFilePath != null) {
      PreferencesService.saveLastPlayedVideo(_currentFilePath!, _fileName);
    }

    // Handle remote:// path (open remote video from video category)
    if (widget.videoPath.startsWith('remote://')) {
      setState(() => _isBuffering = true);
      final resolved = await _resolveRemotePath(widget.videoPath);
      if (resolved == null) {
        debugPrint('Remote video path resolution failed: ${widget.videoPath}');
        if (mounted) setState(() => _isBuffering = false);
        return;
      }
      _currentStreamUrl = resolved;
      player.open(Media(resolved), play: false);
      if (mounted) setState(() => _isBuffering = false);
      return;
    }

    // Handle local proxy URL (streaming: http://127.0.0.1:PORT/stream...)
    // Logging to _currentStreamUrl to clean up streaming session when dispose (HTTP server + background download)
    if (widget.videoPath.startsWith('http://127.0.0.1') ||
        widget.videoPath.startsWith('http://localhost')) {
      _currentStreamUrl = widget.videoPath;
    }

    // For remote files that are being cached, wait until the download completes
    // (download goes to .partial file, then renames to the actual file)
    if (widget.isRemote && !widget.videoPath.startsWith('http')) {
      final file = File(widget.videoPath);
      final initialSize = file.existsSync() ? file.lengthSync() : 0;
      // If file is empty or very small (placeholder), wait for download to complete
      if (initialSize < 1024) { // less than 1KB = placeholder file
        setState(() => _isWaitingForCache = true);
        _cacheCheckTimer = Timer.periodic(const Duration(milliseconds: 500), (timer) {
          if (!mounted) {
            timer.cancel();
            return;
          }
          try {
            if (!file.existsSync()) return;
            final currentSize = file.lengthSync();
            // File size significantly increased = download complete (renamed from .partial)
            if (currentSize > 1024 && currentSize != initialSize) {
              timer.cancel();
              if (mounted) {
                setState(() => _isWaitingForCache = false);
                _openMediaWithRetry();
              }
            }
          } catch (_) {}
        });
        return;
      }
    }
    _openMediaWithRetry();
  }

  void _openMediaWithRetry() {
    // Reset black screen automatic fallback state for each playback session
    _autoHwdecFallbackDone = false;
    _noVideoSeconds = 0;
    _lastVideoParamsWasNull = false;
    WebdavDebugLog.log('[Black screen diagnosis] Open video path=${WebdavDebugLog.mask(widget.videoPath)}'
        'Hard solution=$_useHardwareDecode voCompat=$_voCompatMode');
    _startBlackScreenCheck();
    player.open(Media(widget.videoPath), play: false);
    // startPaused=false (play button on the left side of the "Continue Play" controller) → Play automatically upon entering the venue;
    // The default for other entries is true, keeping the original behavior of "open and stop at the first frame" unchanged.
    if (!widget.startPaused) player.play();
    // Crash location sentinel: There is no log in the section immediately after `open()`. If the process crashes here, the above line
    // "Open video" is the last line of the log - use it to separate "collapse in open" and "collapse after".
    WebdavDebugLog.log('[vp] open() issued player=#${identityHashCode(player)}');
    _autoMatchSubtitle();
  }

  // ─── Black screen automatic soft recovery and rollback ─────────────────────────────────────────────────
  // Some Android models have "sound but no picture" when playing all videos under the mpv hard decryption (hwdec=auto-safe).
  // The player itself has no error events. After playback starts, if there is no video frame output (videoParams is empty), it will be judged.
  // Black screen, automatically reconstructed with software solution and resumed playback, no need for user to switch manually.

  /// Enable black screen detection: Only hard decoding mode is enabled; automatic soft decoding
  /// fallback will occur after detecting that continuous no video frames reach the threshold.
  void _startBlackScreenCheck() {
    _stopBlackScreenCheck();
    if (!_useHardwareDecode) return;
    _blackScreenCheckTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) {
        _stopBlackScreenCheck();
        return;
      }
      if (_autoHwdecFallbackDone) {
        _stopBlackScreenCheck();
        return;
      }
      // Record the moment when videoParams is empty/non-empty (key evidence for black screen diagnosis)
      final vp = player.state.videoParams;
      if (vp == null) {
        if (!_lastVideoParamsWasNull) {
          WebdavDebugLog.log('[Black screen diagnosis] Video frames disappear playing=${player.state.playing}'
              'buffering=${player.state.buffering} hwdec=$_useHardwareDecode voCompat=$_voCompatMode');
          _lastVideoParamsWasNull = true;
        }
      } else {
        if (_lastVideoParamsWasNull) {
          WebdavDebugLog.log('[Black screen diagnosis] Video frame recovery ${vp.w}x${vp.h}'
              'pixel=${vp.pixelformat} hwPixel=${vp.hwPixelformat} '
              'hwdec=$_useHardwareDecode voCompat=$_voCompatMode');
        }
        _lastVideoParamsWasNull = false;
      }
      // It is only determined when playing (paused/not started playing does not count as black screen)
      if (!player.state.playing) {
        _noVideoSeconds = 0;
        return;
      }
      if (vp == null) {
        _noVideoSeconds++;
        if (_noVideoSeconds >= 5) {
          _noVideoSeconds = 0;
          _autoHwdecFallbackDone = true;
          _stopBlackScreenCheck();
          WebdavDebugLog.log('[Black Screen Diagnosis] Trigger automatic soft solution rollback: No video frame for 5 consecutive seconds during playback');
          unawaited(_autoFallbackToSoftDecode());
        }
      } else {
        _noVideoSeconds = 0;
      }
    });
    // Record a picture status snapshot after 3 seconds of playback (you can see whether the picture is normal even if the detection is not triggered)
    Future.delayed(const Duration(seconds: 3), () {
      if (!mounted) return;
      final vp = player.state.videoParams;
      // Texture id: registered to the Flutter engine by the native SurfaceProducer; null = Surface is not created/not registered
      // (The rendering pipeline breaks at the native layer). rect: video output rectangle, null = Resize callback has not been received.
      WebdavDebugLog.log('[Black screen diagnosis] 3-second snapshot playing=${player.state.playing}'
          'videoParams=${vp != null ? "${vp.w}x${vp.h} pixel=${vp.pixelformat} hwPixel=${vp.hwPixelformat}" : "null"} '
          'textureId=${controller.id.value} rect=${controller.rect.value != null ? "${controller.rect.value!.width.toInt()}x${controller.rect.value!.height.toInt()}" : "null"} '
          'buffering=${player.state.buffering} hwdec=$_useHardwareDecode voCompat=$_voCompatMode');
    });
  }

  void _stopBlackScreenCheck() {
    _blackScreenCheckTimer?.cancel();
    _blackScreenCheckTimer = null;
  }

  /// Playback errors are handled in two categories:
  /// 1. vo video output layer error (vo/gpu/shader/display, etc.) - has nothing to do with the decoding method, soft solution and hard solution
  /// Same black screen: enable vo compatibility mode first (shader downgrade bilinear, no need to rebuild),
  /// If there is still no video frame afterward, the software will automatically decode and reconstruct the bottom.
  /// 2. Decoding layer error (hwdec/mediacodec/vdpau/vaapi/vulkan/d3d, etc.) - Hard decoding mode automatically rolls back once to soft decoding.
  void _maybeAutoFallbackOnError(String msg) {
    if (!mounted) return;
    final m = msg.toLowerCase();
    const voKeywords = [
      'vo/', 'video output', 'gpu', 'shader', 'display', 'opengl', 'gl_',
    ];
    const decKeywords = [
      'hwdec', 'mediacodec', 'vdpau', 'vaapi', 'vulkan', 'd3d',
    ];
    if (voKeywords.any((k) => m.contains(k))) {
      unawaited(_enableVoCompatAndRecover());
    } else if (decKeywords.any((k) => m.contains(k)) &&
        _useHardwareDecode &&
        !_autoHwdecFallbackDone) {
      _autoHwdecFallbackDone = true;
      _stopBlackScreenCheck();
      unawaited(_autoFallbackToSoftDecode());
    }
  }

  /// Enable vo compatibility mode: reset scale/cscale/dscale to generic bilinear. mpv will rebuild
  /// the gpu renderer when properties change, usually restoring the image immediately (no need to
  /// rebuild the player). If there is still no video frame after 5 seconds, it will automatically
  /// soft-decode and reconstruct the bottom (reconstruction also maintains compatibility mode).
  Future<void> _enableVoCompatAndRecover() async {
    if (_voCompatMode || !mounted) return;
    _voCompatMode = true;
    _stopBlackScreenCheck();
    WebdavDebugLog.log('[Black Screen Diagnosis] Trigger vo compatibility mode (video output/shader error, downgraded bilinear)');
    try {
      final platform = player.platform;
      if (platform is NativePlayer) {
        await platform.setProperty('scale', 'bilinear');
        await platform.setProperty('cscale', 'bilinear');
        await platform.setProperty('dscale', 'bilinear');
      }
    } catch (e) {
      debugPrint('vo compatibility mode setting failed: $e');
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          L10n.of(context).video_vo_compat,
          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
        ),
        backgroundColor: Theme.of(context).colorScheme.primary,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
    // Wait 5 seconds to see if the picture recovers; if there is still no video frame, rebuild the soft solution
    _blackScreenCheckTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted) return;
      if (player.state.videoParams == null && !_autoHwdecFallbackDone) {
        _autoHwdecFallbackDone = true;
        unawaited(_autoFallbackToSoftDecode());
      }
    });
  }

  /// Automatic soft solution rollback: prompt the user and reuse _switchHwdec to rebuild the player
  /// to resume playback. Force to maintain vo compatibility mode before rebuilding to prevent the
  /// soft solution path from being re-applied with spline36 after rebuilding, resulting in a black
  /// screen.
  Future<void> _autoFallbackToSoftDecode() async {
    if (!mounted || _autoHwdecFallbackDone) return;
    _autoHwdecFallbackDone = true;
    _voCompatMode = true;
    _stopBlackScreenCheck();
    WebdavDebugLog.log('[Black Screen Diagnosis] Trigger automatic software rollback (rebuild player)');
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          L10n.of(context).video_auto_fallback_soft,
          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
        ),
        backgroundColor: Theme.of(context).colorScheme.primary,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
    await _switchHwdec(false);
  }

  Future<void> _autoMatchSubtitle() async {
    if (widget.videoPath.startsWith('http://') || widget.videoPath.startsWith('https://')) {
      return;
    }
    if (widget.videoPath.startsWith('remote://')) {
      return;
    }
    try {
      final videoFile = File(widget.videoPath);
      if (!await videoFile.exists()) return;

      // Priority is given to restoring the external subtitles (persistent mapping) manually specified by the user to avoid having to re-add them after exiting replay.
      final savedSubtitle = PreferencesService.getSubtitleMapping(widget.videoPath);
      if (savedSubtitle != null && await File(savedSubtitle).exists()) {
        if (mounted) {
          setState(() {
            _subtitlePath = savedSubtitle;
            _subtitleEnabled = true;
          });
          // Delay application of subtitles until player initialization is complete
          await Future.delayed(const Duration(milliseconds: 500));
          if (mounted) _applySubtitle(savedSubtitle);
        }
        return;
      }

      final dir = videoFile.parent;
      final videoNameWithoutExt = p.basenameWithoutExtension(widget.videoPath);
      final subtitleExtensions = ['.srt', '.ass', '.ssa', '.vtt', '.sub'];

      String? matchedSubtitle;
      for (final ext in subtitleExtensions) {
        final candidatePath = p.join(dir.path, '$videoNameWithoutExt$ext');
        if (await File(candidatePath).exists()) {
          // VOBSub exists in pairs:.idx is used first (.idx must be passed when mpv loads bitmap subtitles).
          if (ext == '.sub') {
            final idxPath = '${p.withoutExtension(candidatePath)}.idx';
            matchedSubtitle = await File(idxPath).exists() ? idxPath : candidatePath;
          } else {
            matchedSubtitle = candidatePath;
          }
          break;
        }
      }

      if (matchedSubtitle != null && mounted) {
        setState(() {
          _subtitlePath = matchedSubtitle;
          _subtitleEnabled = true;
        });
        // Delay application of subtitles until player initialization is complete
        await Future.delayed(const Duration(milliseconds: 500));
        if (mounted) _applySubtitle(matchedSubtitle);
      }
    } catch (e) {
      debugPrint('Automatic subtitle matching failed: $e');
    }
  }

  void _applySubtitle(String subtitlePath) {
    try {
      // Parse external subtitles and use Flutter overlay rendering to ensure that the font size/position slider is 100% effective
      final ext = p.extension(subtitlePath).toLowerCase();
      final isAss = ext == '.ass' || ext == '.ssa';
      // Plug-in bitmap subtitles:.idx (automatically paired with.sub with the same name),.sub with.idx with the same name, Blu-ray.sup.
      // .sub without.idx pairing is treated as text subtitles (MicroDVD) and takes the text parsing branch.
      final isVobSub = ext == '.idx' ||
          ext == '.sup' ||
          (ext == '.sub' &&
              File('${p.withoutExtension(subtitlePath)}.idx').existsSync());
      // Set style override only for ASS/SSA subtitles; bitmap subtitles such as VOBSub must keep sub-ass-override=no
      final platform = player.platform;
      if (isAss) {
        if (platform is NativePlayer) {
          platform.setProperty('sub-ass-override', 'force');
        }
      } else if (isVobSub) {
        // VOBSub bitmap subtitles: must be set to no for correct rendering.
        // VOBSub consists of.idx (text index) +.sub (bitmap binary) pairs, when mpv is loaded
        // The.idx path must be passed in (automatically paired with.sub with the same name), and Flutter overlay cannot be used
        // Text parsing (bitmap cannot be parsed as cue). This is directly handed over to mpv for rendering, skipping the parsing branch.
        if (platform is NativePlayer) {
          platform.setProperty('sub-ass-override', 'no');
        }
        _externalCues = const [];
        _activeCueIndex = -1;
        player.setSubtitleTrack(
          SubtitleTrack.uri(subtitlePath, title: L10n.of(context).external_subtitle_track),
        );
        // Key fix: Enable mpv native rendering, otherwise bitmap subtitles will not be displayed after decoding
        _syncSubVisibilityForTrack(
          SubtitleTrack.uri(subtitlePath, title: L10n.of(context).external_subtitle_track),
        );
        if (!_subtitleEnabled) {
          player.setSubtitleTrack(SubtitleTrack.no());
          _syncSubVisibilityForTrack(const SubtitleTrack('no', null, null));
        }
        // The font size/position of bitmap subtitles is controlled by mpv itself, and the background style is still applied here (does not affect the bitmap content).
        _applySubtitleBackground();
        if (mounted) setState(() {});
        return;
      }
      List<SubtitleCue>? cues;
      try {
        final content = File(subtitlePath).readAsStringSync();
        cues = SubtitleParser.parse(content, isAss: isAss);
      } catch (e) {
        debugPrint('Failed to parse external subtitles and fell back to mpv rendering: $e');
      }
      if (cues != null && cues.isNotEmpty) {
        _externalCues = cues;
        // Turn off mpv inline subtitle rendering to avoid double display with overlay
        try {
          player.setSubtitleTrack(SubtitleTrack.no());
        } catch (_) {}
        // Text subtitles use Flutter overlay, and mpv native rendering is turned off synchronously
        _syncSubVisibilityForTrack(const SubtitleTrack('no', null, null));
        _startSubtitlePositionSync();
        _updateActiveCue(_position);
        if (mounted) setState(() {});
        return;
      }
      // Analysis failure: Still using mpv for rendering
      player.setSubtitleTrack(
        SubtitleTrack.uri(subtitlePath, title: L10n.of(context).external_subtitle_track),
      );
      // Text subtitles go to SubtitleView, and mpv native rendering is turned off synchronously
      _syncSubVisibilityForTrack(
        SubtitleTrack.uri(subtitlePath, title: L10n.of(context).external_subtitle_track),
      );
      if (!_subtitleEnabled) {
        player.setSubtitleTrack(SubtitleTrack.no());
      }
      _applySubtitleFontSize(_subtitleFontSize);
      _applySubtitlePosition(_subtitlePosition);
      _applySubtitleBackground();
      // When the subtitle track is first loaded, mpv may not have applied the style yet. Delay it by one frame and reapply it to ensure that the size/position takes effect.
      Future.microtask(() {
        if (!mounted) return;
        _applySubtitleFontSize(_subtitleFontSize);
        _applySubtitlePosition(_subtitlePosition);
      });
    } catch (e) {
      debugPrint('Failed to apply subtitles: $e');
    }
  }

  /// Monitor the playback progress and update the external subtitle cue that should be displayed
  /// currently.
  void _startSubtitlePositionSync() {
    _positionSub?.cancel();
    _positionSub = player.stream.position.listen((pos) {
      _updateActiveCue(pos);
    });
  }

  void _updateActiveCue(Duration pos) {
    final total = _externalCues.length;
    if (total == 0) {
      if (_activeCueIndex != -1) {
        _activeCueIndex = -1;
        if (mounted) setState(() {});
      }
      return;
    }
    // ⚠️ This method is hung on the position stream (several times per second). Previously, every tick was fully linearly scanned
    // `_externalCues`: There are thousands of cues in a movie, which means running each progress callback O(n).
    // During playback, most ticks only have three situations, which can be judged in O(1):
    // ① Still stopping on the previous cue; ② Just entering the next cue; ③ Falling in the gap between the two.
    // Only fall back to full scan when there is a jump (seek) or the subtitle file itself is out of order.
    final current = _activeCueIndex;
    var idx = -1;
    if (current >= 0 &&
        current < total &&
        pos >= _externalCues[current].start &&
        pos <= _externalCues[current].end) {
      idx = current;
    } else {
      final next = current + 1;
      if (next < total &&
          pos >= _externalCues[next].start &&
          pos <= _externalCues[next].end) {
        idx = next;
      } else if (current >= 0 &&
          current < total &&
          pos > _externalCues[current].end &&
          (next >= total || pos < _externalCues[next].start)) {
        // Clearance: There are no subtitles clearly, no need to scan
        idx = -1;
      } else if (current < 0 && pos < _externalCues[0].start) {
        // We haven’t reached the first one yet
        idx = -1;
      } else {
        for (var i = 0; i < total; i++) {
          if (pos >= _externalCues[i].start && pos <= _externalCues[i].end) {
            idx = i;
            break;
          }
        }
      }
    }
    if (idx != _activeCueIndex) {
      _activeCueIndex = idx;
      if (mounted) setState(() {});
    }
  }

  void _toggleSubtitle() {
    setState(() {
      _subtitleEnabled = !_subtitleEnabled;
    });
    try {
      // External subtitles use Flutter overlay, just switch visibility, no need to move mpv track
      if (_externalCues.isNotEmpty) return;
      if (_subtitleEnabled && _subtitlePath != null) {
        player.setSubtitleTrack(
          SubtitleTrack.uri(_subtitlePath!, title: L10n.of(context).external_subtitle_track),
        );
        // Synchronize mpv native rendering switch by subtitle type (bitmap on, text off)
        _syncSubVisibilityForTrack(
          SubtitleTrack.uri(_subtitlePath!, title: L10n.of(context).external_subtitle_track),
        );
        _applySubtitleFontSize(_subtitleFontSize);
        _applySubtitlePosition(_subtitlePosition);
        _applySubtitleBackground();
        Future.microtask(() {
          if (!mounted) return;
          _applySubtitleFontSize(_subtitleFontSize);
          _applySubtitlePosition(_subtitlePosition);
        });
      } else {
        player.setSubtitleTrack(SubtitleTrack.no());
        _syncSubVisibilityForTrack(const SubtitleTrack('no', null, null));
      }
    } catch (e) {
      debugPrint('Failed to switch subtitles: $e');
    }
  }

  void _showPlaylist() {
    final hasPlaylist = (_effectivePlaylist != null && _effectivePlaylist!.isNotEmpty) || (widget.assetPlaylist != null && widget.assetPlaylist!.isNotEmpty);
    if (!hasPlaylist) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(L10n.of(context).msg_no_playlist)),
      );
      return;
    }

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => _buildPlaylistPanel(ctx),
    );
  }

  Widget _buildPlaylistPanel(BuildContext ctx) {
    final theme = Theme.of(ctx);
    final playlist = _effectivePlaylist;
    final assetPlaylist = widget.assetPlaylist;
    final playlistLength = playlist?.length ?? assetPlaylist?.length ?? 0;

    return Container(
      decoration: BoxDecoration(
        color: theme.scaffoldBackgroundColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      ),
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Icon(Icons.playlist_play_rounded, color: theme.colorScheme.primary, size: 24),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${L10n.of(context).msg_playlist} ($playlistLength)',
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => Navigator.pop(ctx),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Flexible(
            fit: FlexFit.loose,
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: playlistLength,
              padding: const EdgeInsets.only(bottom: 8),
              itemBuilder: (context, index) {
                String itemTitle = '';
                if (playlist != null) {
                  // Priority is given to the real file name passed in by the caller (the decrypted name of the encrypted file).
                  // Avoid displaying the ciphertext name or basename of streaming URL (e.g. decrypt.mp4?path=...).
                  final titles = widget.playlistTitles;
                  if (titles != null && index < titles.length && titles[index].isNotEmpty) {
                    itemTitle = titles[index];
                  } else {
                    final item = playlist[index];
                    if (item is String) {
                      itemTitle = item.split(RegExp(r'[/\\]')).last;
                    } else if (item is FileSystemEntity) {
                      itemTitle = item.path.split(RegExp(r'[/\\]')).last;
                    }
                  }
                } else if (assetPlaylist != null) {
                  final item = assetPlaylist[index];
                  itemTitle = item.title ?? '';
                }

                final isCurrent = index == _currentIndex;

                return ListTile(
                  leading: Icon(
                    isCurrent ? Icons.play_circle_filled_rounded : Icons.movie_rounded,
                    color: isCurrent ? theme.colorScheme.primary : theme.colorScheme.onSurface.withValues(alpha: 0.6),
                  ),
                  title: Text(
                    itemTitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: isCurrent ? FontWeight.bold : FontWeight.normal,
                      color: isCurrent ? theme.colorScheme.primary : theme.colorScheme.onSurface,
                    ),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    if (!isCurrent) {
                      _playAtIndex(index);
                    }
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _addSubtitle() async {
    try {
      final provider = context.read<FileManagerProvider>();
      final pickedPaths = await InternalFilePickerScreen.show(
        context,
        rootPath: provider.rootPath,
      );
      if (pickedPaths != null && pickedPaths.isNotEmpty && mounted) {
        var subtitlePath = pickedPaths.first;
        // VOBSub bitmap subtitles are composed of.idx (text index) +.sub (bitmap data) pairs,
        // When mpv loads VOBSub, the.idx path must be passed in (it will automatically match the.sub with the same name).
        // If the user selects.sub, it will automatically be mapped to.idx with the same name, otherwise mpv cannot render.
        final pickedExt = p.extension(subtitlePath).toLowerCase();
        if (pickedExt == '.sub') {
          final idxPath = '${p.withoutExtension(subtitlePath)}.idx';
          if (await File(idxPath).exists()) {
            subtitlePath = idxPath;
          }
        }
        setState(() {
          _subtitlePath = subtitlePath;
          _subtitleEnabled = true;
        });
        // Persist the manually specified subtitle path of the video and automatically restore it after exiting replay.
        if (!widget.videoPath.startsWith('http://') &&
            !widget.videoPath.startsWith('https://') &&
            !widget.videoPath.startsWith('remote://')) {
          await PreferencesService.saveSubtitleMapping(widget.videoPath, subtitlePath);
        }
        _applySubtitle(subtitlePath);
      }
    } catch (e) {
      debugPrint('Failed to select subtitle file: $e');
    }
  }

  void _showSubtitleSettings() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E1E2E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        final isLandscape = MediaQuery.of(ctx).orientation == Orientation.landscape;
        final maxHeight = isLandscape 
            ? MediaQuery.of(ctx).size.height * 0.7 
            : MediaQuery.of(ctx).size.height * 0.9;
        
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            return ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxHeight),
              child: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 32),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Center(
                        child: Container(
                          width: 40, height: 4,
                          decoration: BoxDecoration(color: Colors.white24, borderRadius: BorderRadius.circular(2)),
                        ),
                      ),
                      const SizedBox(height: 20),
                      Row(
                        children: [
                          Icon(Icons.subtitles_rounded, color: Theme.of(ctx).colorScheme.primary, size: 24),
                          const SizedBox(width: 12),
                      Text(
                        L10n.of(ctx).msg_subtitle_menu,
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  // Add subtitles button
                  ListTile(
                    leading: Icon(Icons.file_open_rounded, color: Colors.white70, size: 22),
                    title: Text(L10n.of(ctx).msg_add_subtitle, style: TextStyle(color: Colors.white, fontSize: 15)),
                    trailing: Icon(_subtitlePath != null ? Icons.check_circle : Icons.chevron_right,
                        color: _subtitlePath != null ? Theme.of(ctx).colorScheme.primary : Colors.white38, size: 22),
                    onTap: () async {
                      Navigator.pop(ctx);
                      await _addSubtitle();
                    },
                  ),
                  if (_subtitlePath != null) ...[
                    Divider(color: Colors.white12, height: 1),
                    // subtitle switch
                    SwitchListTile(
                      value: _subtitleEnabled,
                      onChanged: (v) {
                        setModalState(() => _subtitleEnabled = v);
                        _toggleSubtitle();
                      },
                      activeColor: Theme.of(ctx).colorScheme.primary,
                      title: Text(_subtitleEnabled ? L10n.of(ctx).msg_subtitle_on : L10n.of(ctx).msg_subtitle_off,
                          style: TextStyle(color: Colors.white, fontSize: 15)),
                      secondary: Icon(_subtitleEnabled ? Icons.subtitles_rounded : Icons.subtitles_off_rounded,
                          color: Colors.white70, size: 22),
                    ),
                  ],
                  Divider(color: Colors.white12, height: 1),
                  // Subtitle size slider
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    child: Row(
                      children: [
                        Icon(Icons.format_size, color: Colors.white70, size: 22),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(L10n.of(ctx).msg_subtitle_size, style: TextStyle(color: Colors.white, fontSize: 15)),
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  Text('12', style: TextStyle(color: Colors.white38, fontSize: 12)),
                                  Expanded(
                                    child: Slider(
                                      value: _subtitleFontSize,
                                      min: 12,
                                      max: 60,
                                      divisions: 24,
                                      activeColor: Theme.of(ctx).colorScheme.primary,
                                      label: _subtitleFontSize.round().toString(),
                                      onChanged: (v) {
                                        setModalState(() => _subtitleFontSize = v);
                                        _applySubtitleFontSize(v);
                                        if (mounted) setState(() {});
                                      },
                                      onChangeEnd: (v) {
                                        PreferencesService.saveSubtitleFontSize(v);
                                      },
                                    ),
                                  ),
                                  Text('60', style: TextStyle(color: Colors.white38, fontSize: 12)),
                                  const SizedBox(width: 8),
                                  SizedBox(
                                    width: 36,
                                    child: Text(
                                      _subtitleFontSize.round().toString(),
                                      style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  Divider(color: Colors.white12, height: 1),
                  // Subtitle position slider
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    child: Row(
                      children: [
                        Icon(Icons.vertical_align_center, color: Colors.white70, size: 22),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(L10n.of(ctx).msg_subtitle_position, style: TextStyle(color: Colors.white, fontSize: 15)),
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  Text(L10n.of(ctx).msg_subtitle_pos_top, style: TextStyle(color: Colors.white38, fontSize: 12)),
                                  Expanded(
                                    child: Slider(
                                      value: _subtitlePosition,
                                      min: 0,
                                      max: 100,
                                      divisions: 20,
                                      activeColor: Theme.of(ctx).colorScheme.primary,
                                      label: _subtitlePosition.round().toString(),
                                      onChanged: (v) {
                                        setModalState(() => _subtitlePosition = v);
                                        _applySubtitlePosition(v);
                                        if (mounted) setState(() {});
                                      },
                                      onChangeEnd: (v) {
                                        PreferencesService.saveSubtitlePosition(v);
                                      },
                                    ),
                                  ),
                                  Text(L10n.of(ctx).msg_subtitle_pos_bottom, style: TextStyle(color: Colors.white38, fontSize: 12)),
                                  const SizedBox(width: 8),
                                  SizedBox(
                                    width: 36,
                                    child: Text(
                                      _subtitlePosition.round().toString(),
                                      style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  Divider(color: Colors.white12, height: 1),
                  // Remove subtitle background transparency layer switch
                  SwitchListTile(
                    value: _subtitleNoBackground,
                    onChanged: (v) {
                      setModalState(() => _subtitleNoBackground = v);
                      _applySubtitleBackground();
                      PreferencesService.saveSubtitleNoBackground(v);
                    },
                    activeColor: Theme.of(ctx).colorScheme.primary,
                    title: Text(L10n.of(ctx).msg_subtitle_no_background,
                        style: TextStyle(color: Colors.white, fontSize: 15)),
                    secondary: Icon(Icons.layers_clear_rounded, color: Colors.white70, size: 22),
                  ),
                ],
              ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// Video player audio equalizer dialog (reusing the audio player's mpv lavfi equalizer). Includes
  /// equalizer presets only, not playback speed/pitch (videos can be individually adjusted via the
  /// top menu).
  void _showEqualizerDialog() {
    showDialog(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setModalState) {
          return DefaultTextStyle(
            style: const TextStyle(color: Colors.white),
            child: AlertDialog(
              backgroundColor: const Color(0xFF1E1E2E),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
              title: Row(
                children: [
                  const Icon(Icons.equalizer_rounded, color: Colors.deepPurpleAccent),
                  const SizedBox(width: 10),
                  Text(L10n.of(context).msgb7c87215, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 18)),
                ],
              ),
              content: SizedBox(
                width: double.maxFinite,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(L10n.of(dialogContext).eq_presets, style: const TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          for (final preset in EqPreset.values)
                            _eqPresetChip(preset, setModalState),
                        ],
                      ),
                      const SizedBox(height: 16),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          icon: const Icon(Icons.restart_alt_rounded, color: Colors.white70, size: 18),
                          label: Text(L10n.of(dialogContext).ui_restore_default, style: const TextStyle(color: Colors.white70)),
                          style: OutlinedButton.styleFrom(
                            side: BorderSide(color: Colors.white.withValues(alpha: 0.2)),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                          ),
                          onPressed: () {
                            setModalState(() => _eqPreset = EqPreset.flat);
                            setState(() {});
                            _eqService.reset();
                            PreferencesService.saveAudioEqPreset('flat');
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: Text(L10n.of(dialogContext).ui_done, style: const TextStyle(color: Colors.deepPurpleAccent, fontWeight: FontWeight.bold, fontSize: 16)),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  /// Equalizer preset chip component.
  Widget _eqPresetChip(EqPreset preset, StateSetter setModalState) {
    final isSelected = _eqPreset == preset;
    return ChoiceChip(
      label: Text(preset.labelL10n(L10n.of(context)), style: TextStyle(fontSize: 12, color: isSelected ? Colors.white : Colors.white70)),
      selected: isSelected,
      selectedColor: Colors.deepPurpleAccent,
      backgroundColor: const Color(0xFF2A2A3E),
      onSelected: (selected) {
        if (!selected) return;
        setModalState(() => _eqPreset = preset);
        setState(() {});
        _eqService.applyPreset(preset);
        PreferencesService.saveAudioEqPreset(preset.key);
      },
    );
  }

  void _applySubtitleFontSize(double size) {
    try {
      final platform = player.platform;
      if (platform is NativePlayer) {
        // Only use sub-font-size to set absolute font size. Previously setting sub-scale at the same time would result in
        // SRT Double scaling, ASS Remove sub-scale because inline styles are ignored and "size does not take effect".
        platform.setProperty('sub-font-size', size.round().toString());
      }
    } catch (e) {
      debugPrint('Failed to set subtitle size: $e');
    }
  }

  void _applySubtitlePosition(double pos) {
    try {
      final platform = player.platform;
      if (platform is NativePlayer) {
        platform.setProperty('sub-pos', pos.round().toString());
      }
    } catch (e) {
      debugPrint('Failed to set subtitle position: $e');
    }
  }

  Future<void> _applySubtitleBackgroundProps(NativePlayer platform) async {
    try {
      if (_subtitleNoBackground) {
        // Remove the subtitle background transparency layer: the background is fully transparent, no borders, no shadows
        await platform.setProperty('sub-back-color', '#00000000');
        await platform.setProperty('sub-border-size', '0');
        await platform.setProperty('sub-shadow-offset', '0');
      } else {
        // Restore default: borderless background color (transparent), border, shadow
        await platform.setProperty('sub-back-color', '#00000000');
        await platform.setProperty('sub-border-size', '3');
        await platform.setProperty('sub-shadow-offset', '1');
      }
    } catch (e) {
      debugPrint('Failed to set subtitle background: $e');
    }
  }

  void _applySubtitleBackground() {
    try {
      final platform = player.platform;
      if (platform is NativePlayer) {
        _applySubtitleBackgroundProps(platform);
      }
    } catch (e) {
      debugPrint('Failed to set subtitle background: $e');
    }
  }

  /// AO gear decision on the video page (issue #102: Camera self-recorded videos are muted on some
  /// new models).
  ///
  /// ## Why make decisions dynamically instead of forcing OpenSL ES forever
  ///
  /// OpenSL ES has been officially deprecated since Android 14 (the official recommendation is to
  /// migrate AAudio), and some new models `ao_opensles` **initialize successfully but make no
  /// sound** (issue #102 on site: Infinix Hot 60i, XOS 15.1 / Android 15 / Helio G81). mpv regards
  /// it as "link establishment is successful" and **will not** fall back to the second audiotrack
  /// in the candidate chain ⇒ The screen is normal and the whole process is muted; the music page
  /// of the same machine is `audiotrack,opensles` ([MpvAoMode.auto]), so it is normal, and other
  /// players (ExoPlayer/VLC, AudioTrack) have sound with the same file.
  ///
  /// ## Why do we still need to force OpenSL ES when background music is alive?
  ///
  /// `ao_audiotrack`'s JNI method cache is libmpv full process static + reference count: background
  /// music (audiotrack) + video page Player repeatedly enters and exits (each time
  /// creating/destroying an audiotrack AO). When the count is reset to zero and the cache is
  /// cleared, another audiotrack thread is still alive ⇒ `CallIntMethod` gets the deleted mid ⇒ ART
  /// abort (SIGABRT, tombstone real hammer "JNI DETECTED ERROR: mid == null"). Therefore, when
  /// music is still playing in the background (audiotrack is occupied on the music side), the video
  /// page maintains OpenSL ES - at this time, if the device happens to be opensles muted, it is a
  /// known trade-off (cheaper than crashing).
  ///
  /// No background music ⇒ Follow user profile (default Auto = audiotrack takes precedence). Side
  /// benefits: Session broadcasting (contentType=MOVIE) for sound effects applications is available
  /// again on the video page.
  MpvAoMode _resolveVideoAoMode() {
    final handler = getAudioHandler();
    if (handler.hasActivePlayer && !handler.videoSession) {
      return MpvAoMode.openSlEs;
    }
    return PreferencesService.getAudioOutputMode();
  }

  void _initListeners() {
    // Idempotent: `_switchHwdec()` This method will be called again after rebuilding the player, and the old subscription must be removed first.
    _cancelPlayerSubs();

    // Troubleshoot remote (WebDAV/OpenList 302, local agent) playback failure: record libmpv error events.
    // It has the same origin as webdav_debug.log, and the release package can also be checked; after the troubleshooting is completed, it will be followed by WebdavDebugLog
    // The main switch is turned off together.
    _playerSubs.add(
      player.stream.error.listen((err) {
        WebdavDebugLog.log('[Player error]$err');
        _maybeAutoFallbackOnError(err.toString());
      }),
    );

    _playerSubs.add(
      player.stream.playing.listen((v) {
        if (v) {
          _everPlayed = true;
          WebdavDebugLog.log(
            'The player starts playing path=${WebdavDebugLog.mask(widget.videoPath)}',
          );
        }
        if (!mounted) return;
        setState(() => _isPlaying = v);
      }),
    );

    _playerSubs.add(
      player.stream.position.listen((p) {
        if (!mounted || _isSeeking) return;
        // ⚠️ media_kit **does no throttling** for `time-pos` (mpv is pushed once for every attribute change),
        // Direct setState is equivalent to rebuilding the entire page every frame (control layer + playlist + subtitle layer are all on the tree).
        // The progress bar and time text are only accurate to seconds ⇒ They are only rebuilt when the "displayed seconds" changes.
        // The reconstruction frequency is reduced from dozens of times per second to 1 time. `_isSeeking` is true when dragging the progress bar,
        // Skip this branch directly, and you won't fight with your fingers.
        if (p.inSeconds == _position.inSeconds) return;
        setState(() {
          _position = p;
          _sliderValue = p.inMilliseconds.toDouble();
        });
      }),
    );

    _playerSubs.add(
      player.stream.duration.listen((d) {
        if (!mounted) return;
        setState(() => _duration = d);
        if (!_hasRestoredPosition && d > Duration.zero) {
          _restorePlaybackPosition();
        }
      }),
    );

    _playerSubs.add(
      player.stream.buffering.listen((v) {
        if (!mounted) return;
        setState(() => _isBuffering = v);
      }),
    );

    _playerSubs.add(
      player.stream.completed.listen((v) {
        if (!v || !mounted) return;
        _clearPlaybackPosition();
        _handlePlaybackCompleted();
      }),
    );
  }

  /// Unsubscribes from all player events (`dispose()` is shared with duplicate `_initListeners()`).
  ///
  /// For the broadcast stream of media_kit, `cancel()` is **synchronous removal of subscribers**
  /// without await; synchronization is maintained here to fit the void constraint of `dispose()`.
  void _cancelPlayerSubs() {
    if (_playerSubs.isEmpty) return;
    for (final sub in _playerSubs) {
      sub.cancel();
    }
    _playerSubs.clear();
  }

  /// Monitor available audio/subtitle track changes and the currently selected track for
  /// audio/subtitle track selection UI.
  void _initTrackListeners() {
    // Idempotent: `_switchHwdec()` This method will be called again after rebuilding the player. Directly overriding a field will make
    // **The old subscription completely loses its reference** (can no longer be canceled) ⇒ It must be explicitly canceled first.
    _tracksSub?.cancel();
    _trackSub?.cancel();
    _tracksSub = player.stream.tracks.listen((tracks) {
      if (!mounted) return;
      setState(() {
        _availableAudioTracks = tracks.audio;
        _availableSubtitleTracks = tracks.subtitle;
      });
      // If the default subtitle track automatically selected by mpv is a bitmap subtitle (such as MKV with the default label VOBSub),
      // Native rendering needs to be turned on to display
      _syncSubVisibilityFromMpv();
    });
    _trackSub = player.stream.track.listen((track) {
      if (!mounted) return;
      setState(() {
        _currentAudioTrack = track.audio;
        _currentSubtitleTrack = track.subtitle;
      });
    });
  }

  /// Select audio track. Passing in AudioTrack.no() means turning off the audio.
  Future<void> _selectAudioTrack(AudioTrack track) async {
    if (!mounted) return;
    setState(() => _currentAudioTrack = track);
    await player.setAudioTrack(track);
  }

  /// Select the subtitle track. Passing in SubtitleTrack.no() means turning off subtitles.
  Future<void> _selectSubtitleTrack(SubtitleTrack track) async {
    if (!mounted) return;
    setState(() {
      _currentSubtitleTrack = track;
      _subtitleEnabled = track.id != 'no';
    });
    // Key fix: Set sub-ass-override before switching subtitle tracks to avoid mpv rendering with wrong overlay mode
    // ASS/SSA Subtitles require force coverage to apply styles; bitmap subtitles such as VOBSub must remain no, otherwise they will not be rendered.
    final platform = player.platform;
    if (platform is NativePlayer) {
      try {
        if (track.id != 'no' && !_isLikelyAssSubtitle(track)) {
          // VOBSub and other bitmap subtitles: must be set to no first, and then switch the subtitle track
          await platform.setProperty('sub-ass-override', 'no');
        }
      } catch (_) {}
    }
    await player.setSubtitleTrack(track);
    // Key fix: media_kit default libass=false will set mpv to sub-visibility=no
    // (decode but not render). Bitmap subtitles (VOBSub/PGS) have no text and cannot be displayed on the Flutter side.
    // MPV native rendering must be turned on; text subtitles remain no and are rendered by Flutter.
    await _syncSubVisibilityForTrack(track);
    // After switching the subtitle track, confirm the sub-ass-override setting again (make sure ASS/SSA subtitles enable force)
    if (track.id != 'no' && _isLikelyAssSubtitle(track)) {
      if (platform is NativePlayer) {
        try {
          await platform.setProperty('sub-ass-override', 'force');
        } catch (_) {}
      }
    }
  }

  /// Determines whether the subtitle track is in ASS/SSA format (based on title/language/file
  /// extension heuristics).
  bool _isLikelyAssSubtitle(SubtitleTrack track) {
    final title = (track.title ?? '').toLowerCase();
    final language = (track.language ?? '').toLowerCase();
    // VOBSub common identifiers: vobsub, dvd, bitmap, idx, sub
    for (final keyword in ['vobsub', 'dvd', 'bitmap']) {
      if (title.contains(keyword) || language.contains(keyword)) return false;
    }
    for (final keyword in ['ass', 'ssa', 'advanced', 'substation']) {
      if (title.contains(keyword) || language.contains(keyword)) return true;
    }
    return false;
  }

  /// Determine whether the subtitle track is a bitmap subtitle (VOBSub/PGS/DVB/XSub). Bitmap
  /// subtitles have no text (the sub-text of mpv is always empty), and neither the SubtitleView nor
  /// the external subtitle overlay on the Flutter side can be displayed, and can only be rendered
  /// into the video screen natively by mpv.
  bool _isBitmapSubtitleTrack(SubtitleTrack track) {
    if (track.id == 'no' || track.id == 'auto') return false;
    final codec = (track.codec ?? '').toLowerCase();
    const bitmapCodecs = [
      'dvd_subtitle', // VOBSub (MKV embedded / plug-in.idx+.sub)
      'vobsub',
      'vob_subtitle',
      'hdmv_pgs_subtitle', // Blu-ray PGS
      'dvb_subtitle',
      'xsub',
    ];
    if (bitmapCodecs.any((c) => codec.contains(c))) return true;
    // External subtitle track (id is the file path): judged by extension
    final id = track.id.toLowerCase();
    if (id.endsWith('.idx') || id.endsWith('.sup')) return true;
    if (id.endsWith('.sub')) {
      // .sub is ambiguous (VOBSub bitmap/MicroDVD text):.idx with the same name is VOBSub
      return File('${p.withoutExtension(track.id)}.idx').existsSync();
    }
    // Bottom line: Title/language contains bitmap keywords
    final title = (track.title ?? '').toLowerCase();
    final language = (track.language ?? '').toLowerCase();
    for (final keyword in ['vobsub', 'pgs', 'bitmap']) {
      if (title.contains(keyword) || language.contains(keyword)) return true;
    }
    return false;
  }

  /// Synchronize mpv native subtitle rendering switch (sub-visibility) by subtitle track type:
  /// - Bitmap subtitles (VOBSub/PGS, etc.): yes, rendered into the video screen by mpv
  /// - Text subtitles/off: no, keep Flutter (SubtitleView/overlay) rendering
  ///
  /// Background: media_kit's default libass=false will set mpv to sub-visibility=no (decode but not
  /// render), causing the embedded VOBSub track to be "detected but not displayed". Media_kit on
  /// the Android side also sets sub-font-provider=none, and mpv cannot render text subtitles.
  /// Therefore, even if yes is turned on by mistake, the text track will not be dual-rendered with
  /// Flutter.
  Future<void> _syncSubVisibilityForTrack(SubtitleTrack track) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    try {
      final visible = track.id != 'no' && _isBitmapSubtitleTrack(track);
      await platform.setProperty('sub-visibility', visible ? 'yes' : 'no');
    } catch (_) {}
  }

  /// Synchronize the native rendering switch according to the subtitle track (sid) actually
  /// selected by mpv. Override the "automatically selected default subtitle track" scenario (such
  /// as MKV with the default tag VOBSub); synchronization of _selectSubtitleTrack prevails when the
  /// user explicitly selects a track.
  Future<void> _syncSubVisibilityFromMpv() async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    if (_currentSubtitleTrack.id != 'auto') return;
    try {
      final sid = await platform.getProperty('sid');
      if (sid == 'no' || sid == 'auto' || sid.isEmpty) {
        await platform.setProperty('sub-visibility', 'no');
        return;
      }
      SubtitleTrack? selected;
      for (final t in _availableSubtitleTracks) {
        if (t.id == sid) {
          selected = t;
          break;
        }
      }
      await platform.setProperty(
        'sub-visibility',
        selected != null && _isBitmapSubtitleTrack(selected) ? 'yes' : 'no',
      );
    } catch (_) {}
  }

  /// Shows the track selection bottom popup.
  void _showAudioTrackSelector() {
    if (!mounted) return;
    _hideTimer?.cancel();
    _showTrackSelectionSheet(
      title: L10n.of(context).msg_audio_track,
      tracks: _availableAudioTracks,
      currentTrack: _currentAudioTrack,
      getTrackId: (t) => t.id,
      getTrackLabel: (t) => _formatTrackLabel(t),
      onSelected: (t) {
        _selectAudioTrack(t);
        Navigator.of(context).pop();
      },
    );
    _startHideTimer();
  }

  /// Display the bottom dialog for subtitle track selection.
  void _showSubtitleTrackSelector() {
    if (!mounted) return;
    _hideTimer?.cancel();
    _showTrackSelectionSheet(
      title: L10n.of(context).msg_subtitle_track,
      tracks: _availableSubtitleTracks,
      currentTrack: _currentSubtitleTrack,
      getTrackId: (t) => t.id,
      getTrackLabel: (t) => _formatTrackLabel(t),
      onSelected: (t) {
        _selectSubtitleTrack(t);
        Navigator.of(context).pop();
      },
    );
    _startHideTimer();
  }

  /// Format track display labels: Title > Language > ID.
  String _formatTrackLabel(dynamic track) {
    final title = track.title;
    final language = track.language;
    final id = track.id;
    if (title != null && title.isNotEmpty) {
      if (language != null && language.isNotEmpty) return '$title ($language)';
      return title;
    }
    if (language != null && language.isNotEmpty) return 'Track $id ($language)';
    return 'Track $id';
  }

  /// Universal track selection bottom popup.
  void _showTrackSelectionSheet({
    required String title,
    required List<dynamic> tracks,
    required dynamic currentTrack,
    required String Function(dynamic) getTrackId,
    required String Function(dynamic) getTrackLabel,
    required void Function(dynamic) onSelected,
  }) {
    final l10n = L10n.of(context);
    final noTrackLabel = title.contains('Audio')
        ? l10n.msg_no_audio_track
        : l10n.msg_no_subtitle_track;
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.black87,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              if (tracks.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    noTrackLabel,
                    style: const TextStyle(color: Colors.white70, fontSize: 14),
                  ),
                )
              else
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: tracks.length,
                    itemBuilder: (_, i) {
                      final t = tracks[i];
                      final selected = getTrackId(t) == getTrackId(currentTrack);
                      return ListTile(
                        dense: true,
                        leading: Icon(
                          selected ? Icons.check_circle : Icons.circle_outlined,
                          color: selected ? Theme.of(context).colorScheme.primary : Colors.white54,
                          size: 20,
                        ),
                        title: Text(
                          getTrackLabel(t),
                          style: TextStyle(
                            color: selected ? Theme.of(context).colorScheme.primary : Colors.white,
                            fontSize: 14,
                          ),
                        ),
                        onTap: () => onSelected(t),
                      );
                    },
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  /// Switch hard decoding/soft decoding: destroy the current Player/Controller and rebuild it with
  /// a new hwdec, reopen the same media and restore the playback position and playback state before
  /// switching.
  Future<void> _switchHwdec(bool useHardware) async {
    if (useHardware == _useHardwareDecode) return;
    if (!mounted) return;
    // Crash positioning sentinel: This method will destroy the old player, and the old player may still be hanging
    // The diagnostic task of "delayed readback of mpv attributes" ⇒ is a high-frequency path to native crashes
    WebdavDebugLog.log('[vp] switchHwdec → hardware=$useHardware (old player will be destroyed)');
    final oldPlayer = player;
    final pos = oldPlayer.state.position;
    final wasPlaying = oldPlayer.state.playing;
    // Resolved playable address: remote stream first _currentStreamUrl, local first _currentFilePath, otherwise original path
    final uri = _currentStreamUrl ?? _currentFilePath ?? widget.videoPath;

    // ⚠️ Changing player during background playback: the notification bar handler still has `oldPlayer`, but `player`
    // It will be replaced immediately. oldPlayer will then be destroyed in postFrame. ⇒ Click on the notification bar after the destruction is completed.
    // Playback is use-after-free ⇒ CRASH_NATIVE. So unbind first: `stopNotification()`
    // Only emit idle + detach, **not** dispose (the old one can still be removed from this page by clicking "Unbind the equalizer first and then destroy it"
    // release in the order), and then hang up the new player again after changing.
    final wasBackgroundMode = _isBackgroundMode;
    if (wasBackgroundMode) {
      getAudioHandler().stopNotification();
    }

    setState(() => _isBuffering = true);

    player = Player(
      configuration: const PlayerConfiguration(
        ready: null,
        logLevel: MPVLogLevel.warn,
        bufferSize: 64 * 1024 * 1024,
      ),
    );
    MpvAudioOutputService.notePlayerCreated(player, 'video-switch');
    controller = VideoController(
      player,
      configuration: VideoControllerConfiguration(
        hwdec: useHardware ? 'auto-safe' : 'no',
      ),
    );
    // First let the Video control switch to the new controller, and then release the old Player in the next frame;
    // The old VideoController will be automatically released with the release callback inside oldPlayer.dispose()
    // (VideoController itself has no dispose() method), which is consistent with the dispose() agreement of this project.
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Unbind the equalizer from this old player before releasing the old player: this avoids _eqService
      // Still points to the destroyed object, and avoids unconditional detach from clearing the af of the **new** player together.
      // (This callback runs after `_eqService.attach(new player)`).
      // ⚠️ You must wait until the unbinding is completed before disposing, otherwise setProperty and dispose will be concurrent ⇒
      // native use-after-free. This path is exactly "black screen automatic soft recovery and fallback"
      // (_autoFallbackToSoftDecode → _switchHwdec), is a high-frequency path for native crashes.
      //
      // ⚠️⚠️ And **must be declared invalid first**: `schedulePlaybackDiagnostics` hung up when starting broadcast
      // The diagnostic task of "Reading back mpv attributes after 3s / 8s" holds **this oldPlayer**. This callback
      // Occurs 5s after starting play (black screen detection)──Colliding head-on with the diagnostic window**: Once the old player is destroyed,
      // After the diagnostic task is resumed, getProperty is called on the released mpv ctx ⇒ use-after-free
      // ⇒ CRASH_NATIVE (no stack on Dart side). This is the root cause of "crash after starting video playback".
      MpvAudioOutputService.abandon(oldPlayer);
      final oldPlatform = oldPlayer.platform;
      if (oldPlatform is NativePlayer) {
        unawaited(
          _eqService.detachIfAttached(oldPlatform).whenComplete(() {
            try {
              oldPlayer.dispose();
            } catch (_) {}
          }),
        );
      } else {
        try {
          oldPlayer.dispose();
        } catch (_) {}
      }
    });

    // Reuse initialized network timeout/subtitle properties (do not set sub-ass-override to avoid damaging VOBSub rendering)
    try {
      final platform = player.platform;
      if (platform is NativePlayer) {
        // After switching the decoding method, you must also reset the audio output options - Player will be rebuilt here.
        // The AO of the new Player has not been initialized yet, so this is the only time to set it up.
        // ⚠️ Use the same caliber as video-init `_resolveVideoAoMode()` to make dynamic decisions
        // (Background music survives ⇒ Force OpenSL ES to prevent JNI cache race; otherwise the user file,
        // Fix issue #102 (new model opensles mute), see init path comments for details.
        await MpvAudioOutputService.configureBeforeOpen(
          player,
          mode: _resolveVideoAoMode(),
          tag: 'video-switch',
        );
        await platform.setProperty('network-timeout', '60');
        // **Same caliber** as initial playback: only remote/proxy sources amplify cache and demultiplex buffer
        // (The default path of the hard solution was previously only cache-secs=10, and the demuxer buffer was extremely small → remote video freezes);
        // Local files do not need large read-ahead. `demuxer-max-bytes` is the upper limit of memory that mpv will really fill up.
        // Unconditionally raising it to 300M will only increase native RSS. Local explicit write 64M - with media_kit
        // Their own default attributes have the same value to avoid the uncertainty of "who writes later and who takes effect".
        if (_isRemoteSource) {
          await platform.setProperty('cache-secs', '60');
          await platform.setProperty('demuxer-max-bytes', '300M');
          await platform.setProperty('demuxer-readahead-secs', '60');
        } else {
          await platform.setProperty('demuxer-max-bytes', '64M');
          await platform.setProperty('demuxer-readahead-secs', '20');
        }
        await platform.setProperty('sub-font-size', _subtitleFontSize.round().toString());
        await platform.setProperty('sub-pos', _subtitlePosition.round().toString());
        await _applySubtitleBackgroundProps(platform);
        // Switching the decoding mode will rebuild the Player, and the old frame loss monitoring must be stopped (its Timer holder has been abandoned
        // platform reference), otherwise it will setProperty on the player being destroyed.
        _stopFrameDropWatch();
        _swQualityTier = 0;
        _cleanWindowsInARow = 0;
        if (!useHardware) {
          await _applySoftwareDecodeOptimizations(platform);
        } else {
          await _applyVideoOutputQuality(platform, highQuality: true);
          // The hard solution also suffers from frame loss observation (only collection, no quality degradation), which is consistent with the initialization paragraph:
          // Otherwise, the frame drops in the playback information will be broken after "switching the decoding mode once".
          await _startFrameDropWatch(platform);
        }
      }
    } catch (e) {
      debugPrint('Failed to set properties after switching decoding mode: $e');
    }
    // After rebuilding the player, keep the internal volume at the maximum and controlled by the system volume.
    player.setVolume(100.0);
    _initListeners();
    // Re-register the track listener after rebuilding the Player (the old subscription will expire with the old Player);
    // Reset subtitle track selection and external subtitle overlay (overlay’s progress subscription has expired with the old Player),
    // Bitmap subtitle rendering switch is resynchronized by mpv actual selection on track event of new session.
    _currentSubtitleTrack = const SubtitleTrack('auto', null, null);
    _externalCues = const [];
    _activeCueIndex = -1;
    _initTrackListeners();
    // After rebuilding the player, reattach the audio equalizer and keep it consistent with the first time you opened it (otherwise, the EQ will become invalid after switching decoding.
    // And after the old player is destroyed, _eqService still points to the expired object). Failed to mount (if the device does not support
    // lavfi filter), _applyGains will clear af internally to restore the sound and will not mute it.
    try {
      final eqPlatform = player.platform;
      if (eqPlatform is NativePlayer) {
        await _eqService.attach(eqPlatform);
        final savedEq = PreferencesService.getAudioEqPreset();
        _eqPreset = EqPresetExtension.fromKey(savedEq);
        await _eqService.applyPreset(_eqPreset);
      }
    } catch (eqErr) {
      debugPrint('Equalizer initialization failed after switching decoding: $eqErr');
    }
    await player.open(Media(uri), play: false);
    if (pos > Duration.zero) {
      try {
        await player.seek(pos);
      } catch (_) {}
    }
    if (wasPlaying) player.play();
    await PreferencesService.saveUseHardwareDecode(useHardware);
    if (mounted) {
      setState(() {
        _useHardwareDecode = useHardware;
        _isBuffering = false;
      });
    }
    // After changing the player, hang up the notification bar again (internally markForegroundHolds(new player) will be displayed).
    // silent: This is an internal reconstruction. It is not the user actively starting background playback, and "Entered background playback" will not appear.
    if (wasBackgroundMode && mounted) {
      unawaited(_attachToBackgroundHandler(silent: true));
    }
  }

  Future<void> _restorePlaybackPosition() async {
    if (_hasRestoredPosition) return;
    if (_currentFilePath != null) {
      final savedMs = PreferencesService.getVideoPlaybackPosition(_currentFilePath!);
      if (savedMs != null && savedMs > 0) {
        final savedPosition = Duration(milliseconds: savedMs);
        if (savedPosition < _duration - const Duration(seconds: 5)) {
          await player.seek(savedPosition);
        }
      }
      _startProgressSaveTimer();
    }
    // Repair: The original unconditional play() here is the true value of "auto-play when opened" at all entrances to the video.
    // Source (open(play:false) then goes from the duration event to this method to start playing).
    // startPaused ("continue playing" card) enters the scene and remains paused; default entry (click the file to play)
    // Or the session will start automatically after it has already started (cut the next episode / finish the broadcast / take over in the background).
    if (!widget.startPaused || _everPlayed) {
      await player.play();
    }
    _hasRestoredPosition = true;
  }

  void _startProgressSaveTimer() {
    _progressSaveTimer?.cancel();
    _progressSaveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!mounted) return;
      _saveCurrentPlaybackPosition();
    });
  }

  /// Video output scaling quality. It has nothing to do with the decoding method - using the vo=gpu
  /// shader, hard decoding/soft decoding also benefits. The default scale of mpv is bilinear,
  /// 480p/720p is obviously soft when zoomed in to full screen, which is the second source of
  /// "fuzzy".
  Future<void> _applyVideoOutputQuality(NativePlayer platform,
      {required bool highQuality}) async {
    // 2026-09-15 Black screen root cause repair: spline36/mitchell High-quality shaders are available on some models GPU
    // Compilation failed on the driver → vo=gpu renderer initialization failed → "Black screen with sound" (decoding/audio is normal,
    // No error event, soft solution and hard solution are also black screen). Hard solutions of 1.1.41 and before do not set this shader (normal).
    // Starting from 1.1.42, spline36 is also used for the hard solution → a black screen appears since then, which is completely consistent with the time point of user feedback.
    // Now always use mpv's default bilinear (compatible on all devices); spline36 on mobile screens
    // The visual gain is so small that it's not worth the risk of a black screen. The highQuality parameter is retained for compatibility with existing call sites.
    try {
      await platform.setProperty('scale', 'bilinear');
      await platform.setProperty('cscale', 'bilinear');
      await platform.setProperty('dscale', 'bilinear');
    } catch (e) {
      debugPrint('Video scaling quality setting failed: $e');
    }
  }

  /// Soft decoding mode performance optimization: **Image quality priority start + adaptive
  /// degradation during runtime**.
  ///
  /// Only called when hwdec=no, not required in hard decoding mode (GPU has been processed
  /// efficiently).
  Future<void> _applySoftwareDecodeOptimizations(NativePlayer platform) async {
    try {
      // Multi-threaded decoding: 0=Automatically allocate threads according to the number of CPU cores
      await platform.setProperty('vd-lavc-threads', '0');
      // Decoding queue: allows decoding to be pre-decoded in an independent thread in advance, and the soft decoding throughput and smoothness are significantly improved.
      await platform.setProperty('vd-queue-enable', 'yes');
      // Allow frame loss to maintain audio and video synchronization: when decoding cannot keep up, priority is given to maintaining audio continuity.
      // ⚠️ The property name is framedrop (no hyphen). Previously written as frame-drop, mpv silently ignored,
      // The exception was swallowed by try/catch, and this "fluency-preserving" setting never really took effect; for the sake of smoothness
      // Moreover, unconditional filter skipping sacrifices image quality, resulting in both "blurry" and "unsmooth" effects.
      await platform.setProperty('framedrop', 'decoder');
      // Demultiplexing/caching: **Same caliber** as initialization paragraph - only remote/proxy sources are amplified.
      // ⚠️ Here 300M/60s was written unconditionally, and it was directly called by the initialized soft solution branch ⇒ Local soft solution
      // Playback will still increase the native RSS to several hundred MB (20s of local disk pre-reading is enough).
      if (_isRemoteSource) {
        await platform.setProperty('demuxer-max-bytes', '300M');
        await platform.setProperty('demuxer-readahead-secs', '60');
        await platform.setProperty('cache-secs', '60');
      }
      // Start with image quality priority (no filtering + spline36)
      _swQualityTier = 0;
      _cleanWindowsInARow = 0;
      await _applyQualityTier(platform);
      // Enable frame loss monitoring, automatically degrade the quality when stuck, and automatically restore after recovery.
      await _startFrameDropWatch(platform);
    } catch (e) {
      debugPrint('Soft solution performance optimization setting failed: $e');
    }
  }

  /// Apply "Image Quality ↔ Performance" related attributes according to the current gear. Tier:
  /// 0=No filtering skip (clearest) 1=Jump non-reference frames 2=Jump bidirectional frames 3=Full
  /// skip (fastest)
  Future<void> _applyQualityTier(NativePlayer platform) async {
    const skiploopfilter = ['none', 'nonref', 'bidir', 'all'];
    final tier = _swQualityTier.clamp(0, 3);
    try {
      await platform.setProperty('vd-lavc-skiploopfilter', skiploopfilter[tier]);
      // fast sacrifices a small amount of decoding accuracy and is only enabled in the already strenuous highest gear
      await platform.setProperty('vd-lavc-fast', tier >= 3 ? '1' : '0');
      await _applyVideoOutputQuality(platform, highQuality: tier < 3);
    } catch (e) {
      debugPrint('Image quality level ($tier) application failed: $e');
    }
  }

  /// Observe the frame loss count of the mpv decoder and automatically increase or decrease the
  /// image quality level according to the time window.
  Future<void> _startFrameDropWatch(NativePlayer platform) async {
    _stopFrameDropWatch();
    try {
      _frameDropCount = 0;
      _frameDropBaseline = 0;
      _renderDropCount = 0;
      _delayedFrameCount = 0;
      _decDropWatchOk = false;
      _renderDropWatchOk = false;
      _delayedDropWatchOk = false;
      await platform.observeProperty('decoder-frame-drop-count', (value) async {
        final n = int.tryParse(value.trim()) ?? 0;
        // When opening a new video source, the count will return to zero. At this time, the baseline will be reset and the image quality will be prioritized, so that it will not be misjudged as "smooth"
        if (n < _frameDropCount) {
          _frameDropBaseline = 0;
          _swQualityTier = 0;
          _cleanWindowsInARow = 0;
        }
        _frameDropCount = n;
      });
      _decDropWatchOk = true;
      // Diagnostics only (see field notes). As long as one of the two properties does not exist on a certain mpv version/rendering backend,
      // An exception will be thrown and the subsequent registrations will be taken away together, so they can try independently and are not involved in each other.
      await _observeDiagnosticCounter(
        platform,
        'frame-drop-count',
        (v) => _renderDropCount = v,
        onRegister: (ok) => _renderDropWatchOk = ok,
      );
      await _observeDiagnosticCounter(
        platform,
        'vo-delayed-frame-count',
        (v) => _delayedFrameCount = v,
        onRegister: (ok) => _delayedDropWatchOk = ok,
      );
      _frameDropWatchTimer = Timer.periodic(
        _frameDropWindow,
        (_) => unawaited(_onFrameDropWindow()),
      );
    } catch (e) {
      debugPrint('Failed to start decoding frame loss monitoring: $e');
    }
  }

  /// Register a "read-only diagnostic count" observation attribute. If it fails, only the debug log
  /// will be written and will not be thrown upward.
  ///
  /// These attribute names are related to the mpv version/rendering backend (some only exist under
  /// specific vo). Failure to register should not affect playback, nor should it affect the
  /// registration of other observation attributes.
  ///
  /// [onRegister] Report the registration result: When registration fails, the count will always
  /// stop at 0. If the caller is not informed, the "Playback Information" will display "Unable to
  /// collect" as "Zero frame loss" (false green).
  Future<void> _observeDiagnosticCounter(
    NativePlayer platform,
    String property,
    void Function(int) assign, {
    void Function(bool ok)? onRegister,
  }) async {
    try {
      await platform.observeProperty(property, (value) async {
        final n = int.tryParse(value.trim());
        if (n != null) assign(n);
      });
      onRegister?.call(true);
    } catch (e) {
      onRegister?.call(false);
      debugPrint('Diagnostic count $property Registration failed (does not affect playback): $e');
    }
  }

  void _stopFrameDropWatch() {
    _frameDropWatchTimer?.cancel();
    _frameDropWatchTimer = null;
  }

  /// End of a monitoring window: decide upshift/downshift based on frame loss increment.
  ///
  /// In hard decoding mode, this method only updates the baseline (the frame number is shown to the
  /// user in "Playback Information") without any degradation: the image quality level is adjusted
  /// to the `vd-lavc-*` group of attributes, and the hard decoding path does not use libavcodec,
  /// and it is useless to change it.
  Future<void> _onFrameDropWindow() async {
    if (!mounted) return;
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    final delta = _frameDropCount - _frameDropBaseline;
    _frameDropBaseline = _frameDropCount;
    if (_useHardwareDecode) return;
    if (delta >= _frameDropDowngradeThreshold) {
      // Decoding continues to fail to keep up: downgrade image quality by one level to smoother
      _cleanWindowsInARow = 0;
      if (_swQualityTier < 3) {
        _swQualityTier++;
        await _applyQualityTier(platform);
      }
    } else if (delta == 0 && _frameDropCount > 0) {
      // No frame loss at all: it will rise after multiple consecutive windows to avoid repeated horizontal jumps near the threshold.
      _cleanWindowsInARow++;
      if (_cleanWindowsInARow >= _cleanWindowsToUpgrade && _swQualityTier > 0) {
        _swQualityTier--;
        _cleanWindowsInARow = 0;
        await _applyQualityTier(platform);
      }
    } else {
      _cleanWindowsInARow = 0;
    }
  }

  void _saveCurrentPlaybackPosition() {
    if (_currentFilePath == null) return;
    if (_position.inSeconds < 5) return;
    if (_position >= _duration - const Duration(seconds: 3)) return;
    PreferencesService.saveVideoPlaybackPosition(_currentFilePath!, _position.inMilliseconds);
    PreferencesService.saveLastPlayedVideo(_currentFilePath!, _fileName);
  }

  void _clearPlaybackPosition() {
    if (_currentFilePath != null) {
      PreferencesService.clearVideoPlaybackPosition(_currentFilePath!);
    }
  }

  /// Accumulated Flutter UI frame consumption (for "playback information" diagnostic purposes,
  /// read-only timing statistics, zero side effects).
  ///
  /// Threshold 33ms ≈ two frames (60fps, next frame 16.7ms): If it exceeds, the frame is obviously
  /// late, and the user can perceive it as frustration. ⚠️ The video screen itself adopts Texture
  /// and does not generate Flutter frame ⇒ `frames` When it almost does not rise, **Don't misread
  /// "no statistics" as "very smooth"** (that just means that the lag is not at the UI layer).
  void _onFrameTimings(List<FrameTiming> timings) {
    for (final t in timings) {
      _uiFrameCount++;
      final ms = t.totalSpan.inMilliseconds;
      if (ms > _uiWorstFrameMs) _uiWorstFrameMs = ms;
      if (ms > 33) _uiJankyFrames++;
    }
  }

  /// Count line formatting: n/a is displayed when this attribute is not collected, **does not
  /// display 0**.
  ///
  /// When the registration of the counting attribute fails, it will always stop at 0, and the
  /// direct display will be confused with "really zero frame loss" - the user reports "clean", but
  /// in our hands we have a conclusion that does not count at all.
  static String _fmtDrop(int value, bool tracked) =>
      tracked ? '$value' : 'n/a (not tracked)';

  /// `size` line in "Playback Information": file size + average bit rate.
  ///
  /// The code rate is the first suspect of lagging - for both 720p, 1.5 Mbps and 20 Mbps have an
  /// order of magnitude difference in the pressure on the decoder and bus, and it can only be
  /// estimated from "file size ÷ duration". The remote source cannot get the reliable size on the
  /// playback page (`_currentFilePath` is empty), just say n/a, no guessing.
  Future<String> _describeMediaSize() async {
    final path = _currentFilePath;
    if (path == null || _isRemoteSource) return 'n/a (remote)';
    try {
      final bytes = await File(path).length();
      if (bytes <= 0) return 'n/a';
      final mb = bytes / (1024 * 1024);
      final secs = _duration.inSeconds;
      if (secs <= 0) return '${mb.toStringAsFixed(1)} MB';
      final mbps = (bytes * 8 / secs) / 1000000;
      return '${mb.toStringAsFixed(1)} MB (~${mbps.toStringAsFixed(1)} Mbps)';
    } catch (_) {
      return 'n/a';
    }
  }

  /// `verdict` Line: Converge the frame loss count into an executable conclusion.
  ///
  /// Users can only say "card" but not "which type of card". Decoding dropped frames =
  /// decoder/CPU/GPU can't keep up, rendering dropped frames = vo/compositor can't make it
  /// (the two have completely different repair directions). The three counts of mpv are **cumulative
  /// values**, so "stuck" will always leave traces, so there is no need to pinch the moment of the
  /// card to take screenshots.
  String _diagnosePlayback() {
    final dec = _frameDropCount;
    final renderSide = _renderDropCount + _delayedFrameCount;
    if (player.state.buffering) {
      return _isRemoteSource
          ? 'starved: network (buffering)'
          : 'starved: storage (buffering)';
    }
    if (!_decDropWatchOk) return 'drop counters unavailable';
    if (dec == 0 && renderSide == 0) {
      // The video pipeline is all green, but the Flutter side is obviously stuck: don’t report clean, just point in the direction.
      if (_uiJankyFrames >= 5) {
        return 'pipeline clean but Flutter UI janky '
            '($_uiJankyFrames frames)';
      }
      final renderTracked = _renderDropWatchOk || _delayedDropWatchOk;
      return renderTracked
          ? 'clean (no drops in ${_position.inSeconds}s)'
          : 'no decode drops in ${_position.inSeconds}s';
    }
    if (renderSide > dec) {
      return 'render-side drops > decode drops (vo/compositor)';
    }
    return 'decode drops >= render drops (decoder bound)';
  }

  /// "Playback information": Replace unrepeatable feedback such as "stuttering" with a string of
  /// numbers that can be copied and sent to developers.
  ///
  /// All are in a read-only state (**deliberately not reading naked native properties** - the
  /// player may be retiring when the user manually triggers it, and naked `getProperty` hits
  /// use-after-free, which is a crash that cannot be caught), so the playback behavior will not
  /// change no matter how many times you watch it. The field names follow the terminology of mpv to
  /// facilitate comparison with official documents.
  Future<void> _showPlaybackInfo() async {
    final vp = player.state.videoParams;
    final ap = player.state.audioParams;
    final hasVideo = vp.w != null || vp.pixelformat != null;
    final video = hasVideo
        ? '${vp.w}x${vp.h} ${vp.pixelformat ?? '?'}'
            '${vp.hwPixelformat != null ? ' hw=${vp.hwPixelformat}' : ''}'
        : 'n/a';
    final hasAudio = ap.sampleRate != null || ap.format != null;
    final audio = hasAudio
        ? '${ap.sampleRate ?? '?'}Hz ${ap.channelCount ?? '?'}ch '
            '${ap.format ?? '?'}'
        : 'n/a';
    final decode = _useHardwareDecode
        ? 'hardware (hwdec=auto-safe)'
        : 'software (hwdec=no)';
    // `buffer` of local files is a **pseudo indicator**: mpv reads the local disk much faster than playing it, and the demuxer will
    // The entire file is read in, and this number increases to close to the film length (the actual measurement 720p/650s shows 389760 ms).
    // It does not mean "buffering is sufficient", only the remote/proxy source is the real signal.
    final buffer = _isRemoteSource
        ? '${player.state.buffer.inMilliseconds} ms'
        : 'n/a (local file)';
    // The hard-coded buffering parameters on this page: No need to ask "which version is installed" when reporting.
    final buffers = _isRemoteSource
        ? 'cache=60s demuxer=300M readahead=60s'
        : 'demuxer=64M readahead=20s';
    final text = <String>[
      'source      : $_sourceKind',
      'decode      : $decode',
      'video       : $video',
      'audio       : $audio',
      'color       : ${vp.primaries ?? '?'} / ${vp.colormatrix ?? '?'}',
      'size        : ${await _describeMediaSize()}',
      // Three counts are listed separately: dec=cannot keep up with decoding, render=too late to display, delayed=delayed display.
      // Which type of "stuck" it is can be determined by looking at these three lines, so you don't have to guess anymore.
      'dec drops   : ${_fmtDrop(_frameDropCount, _decDropWatchOk)}',
      'render drops: ${_fmtDrop(_renderDropCount, _renderDropWatchOk)}',
      'delayed frm : ${_fmtDrop(_delayedFrameCount, _delayedDropWatchOk)}',
      'buffer      : $buffer',
      'buffering   : ${player.state.buffering}',
      'playing     : ${player.state.playing}',
      'quality tier: $_swQualityTier (voCompat=$_voCompatMode)',
      'ui frames   : $_uiFrameCount '
          '(janky $_uiJankyFrames, worst ${_uiWorstFrameMs}ms)',
      'position    : ${_position.inSeconds}s / ${_duration.inSeconds}s',
      'buffers cfg : $buffers',
      'verdict     : ${_diagnosePlayback()}',
    ].join('\n');

    if (!mounted) return;
    final l10n = L10n.of(context);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.video_playback_info),
        content: SingleChildScrollView(
          child: SelectableText(
            text,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: text));
              Navigator.pop(ctx);
            },
            child: Text(l10n.ui_copy),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.ui_close),
          ),
        ],
      ),
    );
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _isPlaying && !_isSeeking) {
        _hideControls();
      }
    });
  }

  void _hideControls() {
    if (!mounted) return;
    _controlsAnimController.reverse();
    setState(() => _controlsVisible = false);
    _syncShellImmersive();
  }

  void _showControls() {
    if (!mounted) return;
    _controlsAnimController.forward();
    setState(() => _controlsVisible = true);
    _startHideTimer();
    _syncShellImmersive();
  }

  /// Report "whether this page is immersive" to the shell: when immersed, the entire navigation bar
  /// is retracted (the video really fills the screen), and the control bar is redisplayed after
  /// being called up.
  ///
  /// Locking (`_isLocked`) does not need to be reported separately - both locking entries are
  /// "change `_isLocked` first and then adjust `_hideControls()`/`_showControls()`", and the new
  /// value can be read directly here.
  void _syncShellImmersive() {
    ShellNavigator.setChildImmersive(!_controlsVisible || _isLocked);
  }

  void _toggleControls() {
    // When locked, tapping the screen also switches the display and concealment: only the unlock button is called up.
    // The control bar body is kept hidden by AnimatedOpacity(opacity: _controlsVisible &&!_isLocked),
    // Avoid accidental touches in the locked state and restore the complete control bar after clicking the unlock button.
    if (_controlsVisible) {
      _hideControls();
    } else {
      _showControls();
    }
  }

  Future<void> _playAtIndex(int index) async {
    if (_effectivePlaylist == null && widget.assetPlaylist == null) return;
    final playlistLength = _effectivePlaylist?.length ?? widget.assetPlaylist?.length ?? 0;
    if (index < 0 || index >= playlistLength) return;

    _saveCurrentPlaybackPosition();
    _progressSaveTimer?.cancel();
    _hasRestoredPosition = false;

    // Reset the subtitle status of the previous video: clear the external subtitle overlay to avoid residual display across videos.
    // Subtitle track restoration auto makes mpv reselect the default track for new videos.
    _externalCues = const [];
    _activeCueIndex = -1;
    _subtitlePath = null;
    _subtitleEnabled = false;
    _currentSubtitleTrack = const SubtitleTrack('auto', null, null);
    try {
      final platform = player.platform;
      if (platform is NativePlayer) {
        // Turn off mpv native subtitle rendering that may be left over from the previous video (bitmap subtitles are turned on)
        await platform.setProperty('sub-visibility', 'no');
      }
    } catch (_) {}

    setState(() {
      _currentIndex = index;
      _position = Duration.zero;
      _duration = Duration.zero;
      _sliderValue = 0;
      _isBuffering = true;
      // Switch videos: Restore pinch zoom to avoid zoom/pan from the previous episode being carried over to the new video
      _videoTransform = Matrix4.identity();
      _isVideoZoomed = false;
      _pinchActive = false;
    });

    // Clean up the last remote streaming session
    await _stopCurrentStream();

    String? newPath;

    if (_effectivePlaylist != null) {
      final item = _effectivePlaylist![index];
      String playPath;
      if (item is String) {
        playPath = item;
      } else if (item is FileSystemEntity) {
        playPath = item.path;
      } else {
        playPath = '';
      }

      // Handling remote:// paths
      if (playPath.startsWith('remote://')) {
        final resolved = await _resolveRemotePath(playPath);
        if (resolved == null) {
          debugPrint('Remote path resolution failed: $playPath');
          if (mounted) setState(() => _isBuffering = false);
          return;
        }
        _currentStreamUrl = resolved;
        playPath = resolved;
      }

      newPath = playPath;

      if (item is AssetEntity) {
        setState(() => _isResolvingAsset = true);
        try {
          final file = await item.file;
          if (file != null && mounted) {
            newPath = file.path;
            player.open(Media(file.path), play: false);
          }
        } catch (e) {
          debugPrint('Error resolving video asset: $e');
        } finally {
          if (mounted) setState(() => _isResolvingAsset = false);
        }
      } else {
        player.open(Media(playPath), play: false);
      }
    } else if (widget.assetPlaylist != null) {
      setState(() => _isResolvingAsset = true);
      try {
        final asset = widget.assetPlaylist![index];
        final file = await asset.file;
        if (file != null && mounted) {
          newPath = file.path;
          player.open(Media(file.path), play: false);
        }
      } catch (e) {
        debugPrint('Error resolving video asset: $e');
      } finally {
        if (mounted) setState(() => _isResolvingAsset = false);
      }
    }

    // Update the last played record and current file path
    if (newPath != null && newPath.isNotEmpty) {
      if (!newPath.startsWith('http://') && !newPath.startsWith('https://')) {
        _currentFilePath = newPath;
        final fileName = newPath.split(RegExp(r'[/\\]')).last;
        PreferencesService.saveLastPlayedVideo(newPath, fileName);
      }
      if (mounted) setState(() {});
    }

    _startHideTimer();
  }

  /// Stop the current remote streaming session
  Future<void> _stopCurrentStream() async {
    if (_currentStreamUrl != null) {
      await RemoteStreamingService.instance.stopStreaming(_currentStreamUrl!);
      _currentStreamUrl = null;
    }
  }

  /// Get the actual playlist used (dynamically constructed lists are preferred)
  List<dynamic>? get _effectivePlaylist => _resolvedPlaylist ?? widget.playlist;

  /// When widget.playlist is empty, automatically scan video files from the directory where the
  /// video is located to build a playlist
  Future<void> _resolvePlaylist() async {
    if (widget.playlist != null && widget.playlist!.isNotEmpty) {
      _resolvedPlaylist = widget.playlist;
      return;
    }
    if (widget.assetPlaylist != null && widget.assetPlaylist!.isNotEmpty) {
      return;
    }

    final currentPath = _getCurrentPlayPath();
    if (currentPath == null) return;
    // Remote path does not build local playlist
    if (currentPath.startsWith('http://') ||
        currentPath.startsWith('https://') ||
        currentPath.startsWith('remote://')) {
      return;
    }

    try {
      final dir = File(currentPath).parent;
      if (!await dir.exists()) return;

      const videoExts = {
        '.mp4', '.mkv', '.avi', '.mov', '.wmv', '.flv',
        '.webm', '.m4v', '.3gp', '.ts', '.mpeg', '.mpg',
      };
      final entities = await dir.list().toList();
      final videos = entities.whereType<File>().where((f) {
        final ext = p.extension(f.path).toLowerCase();
        return videoExts.contains(ext);
      }).toList()
        ..sort((a, b) => a.path.compareTo(b.path));

      if (videos.length > 1 && mounted) {
        final idx = videos.indexWhere((f) => f.path == currentPath);
        setState(() {
          _resolvedPlaylist = videos;
          if (idx >= 0) _currentIndex = idx;
        });
      }
    } catch (e) {
      debugPrint('Failed to build playlist: $e');
    }
  }

  /// Get the current playback path (excluding protocol prefixes such as remote://)
  String? _getCurrentPlayPath() {
    if (widget.videoPath.startsWith('remote://')) {
      return null;
    }
    return widget.videoPath;
  }

  /// Parse remote://{connectionId}|{remotePath} into a playable stream URL
  Future<String?> _resolveRemotePath(String remotePathStr) async {
    try {
      final uriPart = remotePathStr.substring('remote://'.length);
      final separatorIndex = uriPart.indexOf('|');
      if (separatorIndex < 0) return null;
      final connectionId = uriPart.substring(0, separatorIndex);
      final remoteFilePath = uriPart.substring(separatorIndex + 1);
      final fileName = p.basename(remoteFilePath);

      final connections = NetworkConnectionsService.getConnections();
      final conn = connections.where((c) => c.id == connectionId).firstOrNull;
      if (conn == null) {
        debugPrint('Remote connection not found: $connectionId');
        return null;
      }

      final remoteClient = FileManagerProvider.createRemoteClient(conn);
      await remoteClient.connect();

      // Try direct streaming URL first (WebDAV supports HTTP streaming)
      final streamUrl = await remoteClient.getStreamUrl(remoteFilePath);
      if (streamUrl != null) {
        return streamUrl;
      }

      // Non-HTTP streaming protocols (FTP/SFTP, etc.): via local proxy server
      // Independent connections for on-demand random reads (drag progress bar), separate sessions from background sequential downloads
      final seekClient = FileManagerProvider.createRemoteClient(conn);
      try {
        await seekClient.connect();
        // Get the file size and let the agent respond with 206 seekable:
        // 1) The progress bar requires the total time to move;
        // 2) Dragging the progress bar relies on Range random reading (seekClient).
        // When the size is not passed, the agent can only use chunked 200 (cannot seek), and the progress bar does not move.
        // It gets stuck on "Caching" after dragging.
        int? fileSize;
        try {
          final size = await remoteClient.getFileSize(remoteFilePath)
              .timeout(const Duration(seconds: 5));
          if (size > 0) fileSize = size;
        } catch (_) {
          fileSize = null;
        }
        final proxyUrl = await RemoteStreamingService.instance.startStreaming(
          remoteClient, remoteFilePath, fileName,
          fileSize: fileSize,
          seekClient: seekClient,
        );
        return proxyUrl;
      } catch (e) {
        debugPrint('The remote streaming agent failed to start and fell back to download mode: $e');
        try {
          await seekClient.disconnect();
        } catch (_) {}
      }

      // Fallback: Play after complete download
      final cacheDir = Directory('/storage/emulated/0/Z3nF113');
      if (!cacheDir.existsSync()) cacheDir.createSync(recursive: true);
      final cachePath = p.join(cacheDir.path, fileName);
      if (!File(cachePath).existsSync()) {
        await remoteClient.downloadFile(remoteFilePath, cachePath, (progress) {});
      }
      await remoteClient.disconnect();
      return cachePath;
    } catch (e) {
      debugPrint('Failed to parse remote path: $e');
      return null;
    }
  }

  void _onNext() {
    final len = _playlistLength;
    if (len == 0) return;
    if (_isShuffled) {
      if (_shuffleQueue.isEmpty) _buildShuffleQueue();
      _shufflePos++;
      if (_shufflePos >= _shuffleQueue.length) {
        _buildShuffleQueue();
        _shufflePos = 1;
      }
      _playAtIndex(_shuffleQueue[_shufflePos]);
    } else {
      if (_currentIndex + 1 < len) {
        _playAtIndex(_currentIndex + 1);
      } else if (_playbackMode == 1) {
        // list loop: wrap to first
        _playAtIndex(0);
      }
    }
  }

  void _onPrevious() {
    if (_isShuffled) {
      if (_shuffleQueue.isEmpty) _buildShuffleQueue();
      if (_shufflePos > 0) {
        _shufflePos--;
        _playAtIndex(_shuffleQueue[_shufflePos]);
      }
      return;
    }
    if (_currentIndex - 1 >= 0) {
      _playAtIndex(_currentIndex - 1);
    }
  }

  // ─── Playback mode (sequential / list loop / single loop / shuffle) ───

  int get _playlistLength => _effectivePlaylist?.length ?? widget.assetPlaylist?.length ?? 0;

  void _buildShuffleQueue() {
    final len = _playlistLength;
    if (len == 0) return;
    _shuffleQueue = List.generate(len, (i) => i);
    _shuffleQueue.shuffle();
    // Move current video to front so it plays now, rest is shuffled
    _shuffleQueue.remove(_currentIndex);
    _shuffleQueue.insert(0, _currentIndex);
    _shufflePos = 0;
  }

  /// Map unified playback mode to _isShuffled (same scheme as audio player).
  void _applyPlaybackMode(int mode) {
    switch (mode) {
      case 0: // sequential
        _isShuffled = false;
        break;
      case 1: // list loop
        _isShuffled = false;
        break;
      case 2: // single loop
        _isShuffled = false;
        break;
      case 3: // shuffle
        _isShuffled = true;
        _buildShuffleQueue();
        break;
    }
  }

  void _cyclePlaybackMode() {
    final l10n = L10n.of(context);
    setState(() {
      _playbackMode = (_playbackMode + 1) % 4;
      _applyPlaybackMode(_playbackMode);
    });
    final String message;
    switch (_playbackMode) {
      case 0:
        message = l10n.ui_play_mode_sequential;
        break;
      case 1:
        message = l10n.ui_play_mode_list_loop;
        break;
      case 2:
        message = l10n.ui_play_mode_single_loop;
        break;
      case 3:
      default:
        message = l10n.ui_play_mode_shuffle;
        break;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
        backgroundColor: Theme.of(context).colorScheme.primary,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        duration: const Duration(seconds: 1),
      ),
    );
    _showControls();
  }

  /// Called when current video finishes. Decides next action based on playback mode.
  void _handlePlaybackCompleted() {
    final len = _playlistLength;
    if (len <= 1) {
      // Only one video: single loop replays, otherwise stop
      if (_playbackMode == 2) {
        player.seek(Duration.zero);
        player.play();
      }
      return;
    }

    switch (_playbackMode) {
      case 0: // sequential: play next, stop at last
        if (_currentIndex + 1 < len) {
          _playAtIndex(_currentIndex + 1);
        }
        break;
      case 1: // list loop: play next, wrap to first
        _playAtIndex((_currentIndex + 1) % len);
        break;
      case 2: // single loop: replay current
        player.seek(Duration.zero);
        player.play();
        break;
      case 3: // shuffle: play next shuffled index
        if (_shuffleQueue.isEmpty) _buildShuffleQueue();
        _shufflePos++;
        if (_shufflePos >= _shuffleQueue.length) {
          // End of shuffle queue: rebuild and start from beginning
          _buildShuffleQueue();
          _shufflePos = 1; // skip current (at index 0)
        }
        final nextIndex = _shuffleQueue[_shufflePos];
        _playAtIndex(nextIndex);
        break;
    }
  }

  void _onTogglePlayPause() {
    if (_isLocked) return;
    player.playOrPause();
    _showControls();
  }

  void _onHorizontalDragStartAt(Offset globalPosition) {
    if (_isLocked) return;
    _isHorizontalDragging = true;
    _dragStartX = globalPosition.dx;
    _dragStartPosition = _position;
    _dragSeekDelta = 0;
    _hideTimer?.cancel();
    _wasPlayingBeforeDrag = player.state.playing;
    if (_wasPlayingBeforeDrag) {
      // Drag during playback: Do not pause the video to avoid staying in the paused state after dragging.
      setState(() {
        _isPreviewDragging = false;
        _previewImage = null;
      });
    } else {
      // Paused state drag: keep frame preview screenshot
      player.pause();
      setState(() {
        _isPreviewDragging = true;
        _previewImage = null;
        _previewTarget = _position;
      });
      _schedulePreviewCapture();
    }
  }

  void _onHorizontalDragUpdateAt(double globalDx) {
    if (_isLocked || !_isHorizontalDragging) return;
    final screenWidth = MediaQuery.of(context).size.width;
    if (screenWidth <= 0) return;
    // Fixed rate seek (issue #33 feedback): decoupled from the video duration, horizontal sliding to fill one screen = ±90 seconds.
    // The old implementation is based on the duration ratio (full screen = total duration/2), and a two-hour video will jump for 150 seconds or more if it slides slightly.
    final deltaX = globalDx - _dragStartX;
    final seekSec = (deltaX / screenWidth * _fullSwipeSeekSeconds).round();
    final targetPos = _dragStartPosition + Duration(seconds: seekSec);
    final clampedMs = targetPos.inMilliseconds.clamp(Duration.zero.inMilliseconds, _duration.inMilliseconds);
    final clampedTarget = Duration(milliseconds: clampedMs);
    setState(() {
      _dragSeekDelta = seekSec;
      _seekSeconds = seekSec.abs();
      _showSeekRight = seekSec > 0;
      _showSeekLeft = seekSec < 0;
      _previewTarget = clampedTarget;
    });
    _schedulePreviewCapture();
  }

  void _onHorizontalDragEnd() {
    if (_isLocked || !_isHorizontalDragging) return;
    _isHorizontalDragging = false;
    final newPos = _dragStartPosition + Duration(seconds: _dragSeekDelta);
    final clampedMs = newPos.inMilliseconds.clamp(Duration.zero.inMilliseconds, _duration.inMilliseconds);
    final target = Duration(milliseconds: clampedMs);
    player.seek(target);
    _previewDebounceTimer?.cancel();
    setState(() {
      _isPreviewDragging = false;
      _previewImage = null;
    });
    // Playing before dragging: automatically resumes playback after seek and no longer stays in paused state
    if (_wasPlayingBeforeDrag && !player.state.playing) {
      player.play();
    }
    _seekIndicatorTimer?.cancel();
    _seekIndicatorTimer = Timer(const Duration(milliseconds: 400), () {
      if (mounted) {
        setState(() {
          _showSeekLeft = false;
          _showSeekRight = false;
          _seekSeconds = 0;
        });
      }
    });
    _startHideTimer();
  }

  /// Debounced frame capture: seeks to [_previewTarget] and takes a screenshot, throttled so
  /// frequent drag updates don't hammer the player.
  void _schedulePreviewCapture() {
    if (!mounted || !_isPreviewDragging) return;
    _previewDebounceTimer?.cancel();
    _previewDebounceTimer = Timer(const Duration(milliseconds: 400), () async {
      if (!mounted || !_isPreviewDragging) return;
      try {
        await player.seek(_previewTarget);
        final bytes = await player.screenshot();
        if (mounted && _isPreviewDragging) {
          setState(() => _previewImage = bytes);
        }
      } catch (_) {}
    });
  }

  /// Drag vertically with one finger (up and down on the left/right side) and pass in the dy
  /// increment of the focus of this frame. The side on which brightness and volume are distributed
  /// is determined by [_brightnessOnLeft] (can be configured in the player menu "Gesture Settings";
  /// the default is left brightness and right volume, consistent with mainstream players).
  void _onVerticalDragDelta(double dyDelta, bool isLeft) {
    if (_isLocked) return;
    final delta = -dyDelta / 250.0;
    if (isLeft == _brightnessOnLeft) {
      setState(() {
        _brightness = (_brightness + delta).clamp(0.1, 1.0);
        _showBrightnessSlider = true;
        _showVolumeSlider = false;
      });
    } else {
      final newVolume = (_volume + delta).clamp(0.0, 1.0);
      _setSystemVolume(newVolume);
      PreferencesService.saveVideoVolume(newVolume);
      setState(() {
        _volume = newVolume;
        _isMuted = newVolume == 0;
        _showVolumeSlider = true;
        _showBrightnessSlider = false;
      });
    }

    _sliderTimer?.cancel();
    _sliderTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) {
        setState(() {
          _showVolumeSlider = false;
          _showBrightnessSlider = false;
        });
      }
    });
  }

  /// ── Two-finger zoom screen + single-finger gesture unified entrance ──
  ///
  /// The gesture partition originally registered horizontal/vertical Drag recognizers separately; after using the Scale recognizer, it can be registered simultaneously
  /// Recognize two-finger pinching (zooming screen) and single-finger dragging (horizontal seek / vertical volume and brightness):
  /// * Two fingers (pointerCount > 1): Enter [_pinchActive], zoom screen
  /// * Single finger: Route to horizontal seek or vertical volume/brightness by displacement spindle (consistent with original behavior,
  /// The axis determined first is exclusive, and the other axis does not respond)
  ///
  /// [verticalSide]: Gesture partitions are on the left and right sides of the screen (true=left,
  /// false=right), used for brightness/volume distribution of vertical sliding (configured by
  /// [_brightnessOnLeft]); null means the middle partition, which does not respond to vertical
  /// sliding (refer to NextPlayer three-partition gesture design).
  void _onScaleStart(ScaleStartDetails details, bool? verticalSide) {
    if (_isLocked) return;
    if (details.pointerCount > 1) {
      // The second finger falls: If the single-finger seek is already in progress, press drag to end it (execute seek)
      if (_isHorizontalDragging) {
        _onHorizontalDragEnd();
      }
      _pinchActive = true;
      _singleDragAxis = 0;
      _pinchStartFocal = details.localFocalPoint;
      _pinchBaseMatrix = _videoTransform.clone();
      _hideTimer?.cancel();
      return;
    }
    // Single finger: record the starting point, and the axial displacement is determined after it exceeds the threshold.
    _singleDragAxis = 0;
    _singleDragStart = details.localFocalPoint;
  }

  void _onScaleUpdate(ScaleUpdateDetails details, bool? verticalSide) {
    if (_isLocked) return;
    if (_pinchActive || details.pointerCount > 1) {
      _applyPinch(details);
      return;
    }
    // Single finger routing
    if (_singleDragAxis == 0) {
      final dx = (details.localFocalPoint.dx - _singleDragStart.dx).abs();
      final dy = (details.localFocalPoint.dy - _singleDragStart.dy).abs();
      if (dx > 10 && dx > dy) {
        _singleDragAxis = 1;
        _onHorizontalDragStartAt(_singleDragStart);
      } else if (dy > 10 && dy >= dx) {
        // Middle partition does not respond to vertical sliding (verticalSide == null)
        _singleDragAxis = verticalSide != null ? 2 : 0;
      }
      if (_singleDragAxis == 0) return;
    }
    if (_singleDragAxis == 1) {
      _onHorizontalDragUpdateAt(details.localFocalPoint.dx);
    } else {
      _onVerticalDragDelta(details.focalPointDelta.dy, verticalSide!);
    }
  }

  void _onScaleEnd(ScaleEndDetails details) {
    if (_pinchActive) {
      _pinchActive = false;
      _startHideTimer();
      return;
    }
    if (_singleDragAxis == 1 && _isHorizontalDragging) {
      _onHorizontalDragEnd();
    }
    _singleDragAxis = 0;
  }

  /// Double-click the left and right areas to fast forward/rewind (refer to NextPlayer, default ±10
  /// seconds). Reuse the horizontal seek indicator UI (_showSeekLeft/_showSeekRight).
  void _doubleTapSeek(int seconds) {
    if (_isLocked) return;
    final target = _position + Duration(seconds: seconds);
    final clampedMs = target.inMilliseconds.clamp(
        Duration.zero.inMilliseconds, _duration.inMilliseconds);
    player.seek(Duration(milliseconds: clampedMs));
    setState(() {
      _seekSeconds = _doubleTapSeekSeconds;
      _showSeekRight = seconds > 0;
      _showSeekLeft = seconds < 0;
    });
    _seekIndicatorTimer?.cancel();
    _seekIndicatorTimer = Timer(const Duration(milliseconds: 400), () {
      if (mounted) {
        setState(() {
          _showSeekLeft = false;
          _showSeekRight = false;
          _seekSeconds = 0;
        });
      }
    });
    _showControls();
  }

  /// The dialog at the bottom of "Gesture Settings": press and hold to customize the double speed +
  /// slide up and down to configure the left and right sides of brightness/volume.
  Future<void> _showGestureSettingsSheet() async {
    _showControls();
    await showModalBottomSheet(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) => SafeArea(
        child: StatefulBuilder(
          builder: (sheetCtx, setSheetState) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 4),
                child: Text(
                  L10n.of(context).gesture_settings,
                  style: Theme.of(sheetCtx).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                child: Text(
                  L10n.of(context).long_press_speed,
                  style: Theme.of(sheetCtx).textTheme.labelMedium?.copyWith(
                        color: Theme.of(sheetCtx).colorScheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
              ...[1.25, 1.5, 2.0, 3.0].map(
                (v) => RadioListTile<double>(
                  value: v,
                  groupValue: _longPressSpeed,
                  dense: true,
                  title: Text('${v}x'),
                  onChanged: (nv) {
                    if (nv == null) return;
                    setSheetState(() => _longPressSpeed = nv);
                    PreferencesService.saveVideoLongPressSpeed(nv);
                    setState(() => _longPressSpeed = nv);
                  },
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                child: Text(
                  L10n.of(context).vertical_sides,
                  style: Theme.of(sheetCtx).textTheme.labelMedium?.copyWith(
                        color: Theme.of(sheetCtx).colorScheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
              RadioListTile<bool>(
                value: true,
                groupValue: _brightnessOnLeft,
                dense: true,
                title: Text(L10n.of(context).brightness_on_left),
                onChanged: (nv) {
                  if (nv == null) return;
                  setSheetState(() => _brightnessOnLeft = nv);
                  PreferencesService.saveVideoBrightnessOnLeft(nv);
                  setState(() => _brightnessOnLeft = nv);
                },
              ),
              RadioListTile<bool>(
                value: false,
                groupValue: _brightnessOnLeft,
                dense: true,
                title: Text(L10n.of(context).volume_on_left),
                onChanged: (nv) {
                  if (nv == null) return;
                  setSheetState(() => _brightnessOnLeft = nv);
                  PreferencesService.saveVideoBrightnessOnLeft(nv);
                  setState(() => _brightnessOnLeft = nv);
                },
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  /// Apply pinch zoom: new matrix = focus translation × scale around starting focus × base matrix.
  /// The zoom range is clamped to 1.0–5.0; zooming back to 1.0 reverts directly (clearing residual
  /// translation).
  void _applyPinch(ScaleUpdateDetails details) {
    final s = details.scale;
    final base = _pinchBaseMatrix;
    final baseScale = base.getMaxScaleOnAxis();
    Matrix4 m;
    if (s <= 1.001) {
      m = Matrix4.identity();
    } else {
      var effective = s;
      if (baseScale * effective > 5.0) {
        effective = 5.0 / baseScale;
      }
      final fdx = details.localFocalPoint.dx - _pinchStartFocal.dx;
      final fdy = details.localFocalPoint.dy - _pinchStartFocal.dy;
      final fx = _pinchStartFocal.dx;
      final fy = _pinchStartFocal.dy;
      m = Matrix4.identity()
        ..translateByDouble(fdx, fdy, 0, 1)
        ..translateByDouble(fx, fy, 0, 1)
        ..scaleByDouble(effective, effective, 1, 1)
        ..translateByDouble(-fx, -fy, 0, 1)
        ..multiply(base);
    }
    setState(() {
      _videoTransform = m;
      _isVideoZoomed = !m.isIdentity();
    });
  }

  /// "Restore Screen" button: Clear zoom and pan and restore the original screen.
  void _resetVideoZoom() {
    setState(() {
      _videoTransform = Matrix4.identity();
      _isVideoZoomed = false;
      _pinchActive = false;
    });
    _showControls();
  }

  /// Read the current media volume from the system and sync it to the UI. Fixed the player's
  /// internal volume at 100, leaving the system volume as the only level of control.
  Future<void> _syncVolumeFromSystem({
    bool setPlayerVolume = false,
    bool showIndicator = true,
  }) async {
    try {
      final systemVolume = await _volumeChannel.invokeMethod<double>('getStreamVolume');
      if (systemVolume == null || !mounted) return;
      final changed = (_volume - systemVolume).abs() > 0.001;
      if (changed) {
        // When entering the first alignment (showIndicator=false), only the system volume is silently adopted, and the slider prompt is not played.
        // Avoid "the volume bar flashes as soon as you enter the playback page"; the synchronization triggered by polling/external keys will only prompt later.
        setState(() {
          _volume = systemVolume;
          _isMuted = systemVolume == 0;
          if (showIndicator) _showVolumeSlider = true;
        });
        if (showIndicator) {
          _sliderTimer?.cancel();
          _sliderTimer = Timer(const Duration(milliseconds: 1200), () {
            if (mounted) setState(() => _showVolumeSlider = false);
          });
        }
      }
      if (setPlayerVolume) {
        player.setVolume(100.0);
      }
    } catch (e) {
      debugPrint('Failed to sync system volume: $e');
    }
  }

  /// Set the system media volume (0.0 ~ 1.0).
  Future<void> _setSystemVolume(double volume) async {
    try {
      await _volumeChannel.invokeMethod('setStreamVolume', {'volume': volume});
    } catch (e) {
      debugPrint('Failed to set system volume: $e');
    }
  }

  /// Enable polling to ensure that external volume adjustments such as the notification panel are
  /// synced to the in-app slider in real time.
  void _startVolumePolling() {
    _volumePollTimer?.cancel();
    _volumePollTimer = Timer.periodic(const Duration(milliseconds: 300), (_) {
      _syncVolumeFromSystem();
    });
  }

  void _startLongPress() {
    if (_isLocked) return;
    _previousSpeed = _playbackSpeed;
    player.setRate(_longPressSpeed);
    setState(() => _isLongPressSpeed = true);
  }

  void _endLongPress() {
    if (!_isLongPressSpeed) return;
    player.setRate(_previousSpeed);
    setState(() => _isLongPressSpeed = false);
  }

  void _toggleFullScreen() {
    // Manual full screen button: Toggle target full screen state and force/restore corresponding orientation.
    // Decoupled from system auto-rotation - clear user intent takes precedence (manually lock/unlock landscape screen).
    final newFullScreen = !_isFullScreen;
    _userLockedFullScreen = newFullScreen;
    setState(() => _isFullScreen = newFullScreen);
    if (newFullScreen) {
      // Enter full screen: lock landscape + immersion (ensure full screen in landscape regardless of current portrait or landscape orientation).
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      // edge-to-edge: Let the video screen fill the system gesture area and eliminate the fixed black border on the left.
      _setEdgeToEdge(true);
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeRight,
        DeviceOrientation.landscapeLeft,
      ]);
    } else {
      // Exit full screen:
      // - If you are currently in landscape mode (mostly the system automatically enters full screen and then exits manually), force the switch back to portrait mode.
      // Avoid the "horizontal but not full screen" rotated screen look and feel;
      // - Restore allowing horizontal and vertical screens (return system automatic rotation) and display system bars according to preference.
      // Reset edge-to-edge and return system gesture area avoidance (handled by SafeArea).
      _setEdgeToEdge(false);
      final forcePortrait = _currentOrientation == Orientation.landscape;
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
      SystemChrome.setPreferredOrientations(
        forcePortrait
            ? [DeviceOrientation.portraitUp]
            : [
                DeviceOrientation.landscapeRight,
                DeviceOrientation.landscapeLeft,
                DeviceOrientation.portraitUp,
              ],
      );
    }
    _showControls();
  }

  @override
  void dispose() {
    // Be sure to reset the shell immersion state when leaving the play page, otherwise the bottom bar will remain hidden after returning to the home page.
    ShellNavigator.setChildImmersive(false);
    // Crash positioning sentinel: `dispose` is the last piece of Dart code before releasing the player on this page.
    // If the log stops at this line and there is no more content, the crash occurred in the release chain (see
    // `_disposePlayerAfterEqDetach` and `MpvAudioOutputService.abandon`).
    WebdavDebugLog.log('[vp] dispose start (bgMode=$_isBackgroundMode)');
    // Resume the remote thumbnail queue (paired with beginPlayback in _startPlayback).
    MediaThumbnailService.endPlayback();
    _hideTimer?.cancel();
    _positionSub?.cancel();
    _tracksSub?.cancel();
    _trackSub?.cancel();
    // ⚠️ Remove the event subscription hanging on the player: the player will be retained (continue playing) in background play mode.
    // `_switchHwdec()` will also rebuild the player ⇒ If it is not removed, it will be permanently leaked (see _playerSubs).
    _cancelPlayerSubs();
    _seekIndicatorTimer?.cancel();
    _previewDebounceTimer?.cancel();
    _sliderTimer?.cancel();
    _volumePollTimer?.cancel();
    _cacheCheckTimer?.cancel();
    _aspectToastTimer?.cancel();
    _progressSaveTimer?.cancel();
    _sleepTimer?.cancel();
    _stopBlackScreenCheck();
    // ⚠️ The frame loss monitoring Timer.periodic must also be stopped (previously it was only stopped in `_switchHwdec()`,
    // Missing this method): It will wake up once for each window, although the first line of `_onFrameDropWindow()`
    // `if (!mounted) return` blocks the native call, but ** always leaves a never when entering and exiting the play page.
    // The canceled cycle timer** continues to accumulate when it is entered and exited repeatedly (it is only started in the soft solution path).
    _stopFrameDropWatch();
    // UI frame statistics callbacks must also be removed in pairs - the same reason as above: stay on SchedulerBinding
    // That is, every time you enter and exit the play page, a closure is accumulated that is never released (and it holds the unloaded State).
    SchedulerBinding.instance.removeTimingsCallback(_onFrameTimings);
    _saveCurrentPlaybackPosition();
    _controlsAnimController.dispose();
    // This page will be destroyed soon and the player will no longer be held ⇒ Cancel the registration. After that, it is safe to "close"/change the link in the notification bar.
    // Retire it (see the note of Z3nF113AudioHandler._foregroundPlayer).
    // ⚠️Must have **player identity** to cancel: unconditional clearing when multiple playback pages are superimposed will accidentally damage another page that is still in use.
    // player, causing it to be recycled as an unowned object ⇒ CRASH_NATIVE.
    getAudioHandler().clearForegroundHolds(player);
    if (_isBackgroundMode) {
      // Background playback: The player, equalizer, and remote streaming session are retained and continue to be controlled by the notification bar media controller.
      // The skip callback is not cleared (the notification bar will not trigger song switching when there is no queue).
      final handler = getAudioHandler();
      handler.setSkipCallback(null);
      // The player hanging on the notification bar is not the player on this page (for example, when "repeatedly opening the same video", this page
      // The newly created player has not been attached, `currentPlayer` is still the previous one): This page is still responsible for
      // Free it, otherwise it will leak an mpv instance (native memory + decoding thread) every time it is opened.
      if (handler.currentPlayer != player) {
        _disposePlayerAfterEqDetach(player);
      }
    } else {
      // Clean up the remote streaming session: fire-and-forget but make sure to do it asynchronously.
      // dispose() cannot be async (Framework requires void),
      // But stopStreaming will internally call client.disconnect() to cancel the download.
      _stopCurrentStream();
      // ⚠️ Wait for the equalizer to be unbound before destroying the player (see _disposePlayerAfterEqDetach for the reason).
      _disposePlayerAfterEqDetach(player);
      getAudioHandler().detach();
    }
    // Reset edge-to-edge when leaving the play page to avoid affecting the layout of other pages.
    _setEdgeToEdge(false);
    final hideNav = PreferencesService.getHideNavigationBar();
    if (hideNav) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: [SystemUiOverlay.top]);
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values);
    }
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    super.dispose();
  }

  /// Enable edge-to-edge in full screen (the video screen extends to the system gesture navigation
  /// area, eliminating the fixed black border on the left); exit full screen reset, and return to
  /// normal avoidance by Flutter SafeArea.
  static const MethodChannel _edgeToEdgeChannel =
      MethodChannel('com.n1g31.z3nf113/edge_to_edge');

  Future<void> _setEdgeToEdge(bool enable) async {
    try {
      await _edgeToEdgeChannel.invokeMethod(enable ? 'enable' : 'disable');
    } on PlatformException catch (e) {
      debugPrint('[Z3nF113] edge-to-edge failed: $e');
    }
  }

  String get _fileName {
    // Priority is given to the real file name passed in by the caller (the decrypted name of the encrypted file).
    // Otherwise the streaming URL (e.g. decrypt.mp4?path=...) or ciphertext name will be displayed.
    final titles = widget.playlistTitles;
    if (titles != null && _currentIndex < titles.length && titles[_currentIndex].isNotEmpty) {
      final t = titles[_currentIndex];
      return t.length > 40 ? '${t.substring(0, 37)}...' : t;
    }
    String currentPath = widget.videoPath;
    if (_effectivePlaylist != null && _currentIndex < _effectivePlaylist!.length) {
      final item = _effectivePlaylist![_currentIndex];
      if (item is String) {
        currentPath = item;
      } else if (item is FileSystemEntity) {
        currentPath = item.path;
      } else if (item is AssetEntity) {
        currentPath = item.title ?? L10n.of(context).video_fallback_title;
      }
    } else if (widget.assetPlaylist != null && _currentIndex < widget.assetPlaylist!.length) {
      currentPath = widget.assetPlaylist![_currentIndex].title ?? L10n.of(context).video_fallback_title;
    }
    final name = currentPath.split('/').last.split('\\').last;
    return name.length > 40 ? '${name.substring(0, 37)}...' : name;
  }

  /// The formatting duration is HH:MM:SS / MM:SS
  String _formatDuration(Duration d) {
    if (d < Duration.zero) d = Duration.zero;
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    final s = d.inSeconds.remainder(60);
    if (h > 0) {
      return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  /// Frame preview screen when dragging horizontally: display captured frame thumbnail + timestamp
  Widget _buildFramePreview() {
    final timeStr = _formatDuration(_previewTarget);
    return Container(
      width: 200,
      height: 120,
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(8),
        boxShadow: const [
          BoxShadow(color: Colors.black54, blurRadius: 12, spreadRadius: 2),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          Expanded(
            child: _previewImage != null
                ? Image.memory(
                    _previewImage!,
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    // Frame preview screenshots are full-screen resolution bytes, limiting the decoding size to avoid
                    // Java Bitmap OOM on low memory devices (issue #54)
                    cacheWidth: 720,
                  )
                : Container(
                    color: Colors.black87,
                    child: const Center(
                      child: SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white70,
                        ),
                      ),
                    ),
                  ),
          ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(vertical: 4),
            color: Colors.black87,
            child: Text(
              timeStr,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Build a video frame based on the current scaling mode.
  /// Refer to the semantic implementation of VLC (libVLC MediaPlayer.ScaleType):
  /// - 0 original ratio = BEST_FIT proportional adaptation, may leave black edges (BoxFit.contain)
  /// - 1 stretch fill = FILL stretch fill, the screen will be deformed (BoxFit.fill)
  /// - 2 center = ORIGINAL original size center (BoxFit.none)
  /// - 3 fill screen = FIT_SCREEN Proportionally cropped to fill, no black borders (BoxFit.cover)
  /// - 4 16:9 = lock container ratio + video is cropped to fill (AspectRatio + cover)
  /// - 5 4:3 = Same as above
  /// - 6 Custom = Same as above
  /// Key point: The old implementation of fixed ratio uses BoxFit.fill, which causes the picture to be stretched and deformed (inconsistent with VLC);
  /// VLC's SURFACE_xx locks the Surface container to a specified ratio and fills the video in cover mode.
  /// Therefore, the fixed proportion here is uniformly changed to BoxFit.cover (equal proportion cutting, no deformation, no black edges).
  Widget _buildVideoSurface() {
    BoxFit fit;
    double? forcedRatio;
    switch (_aspectRatioMode) {
      case 1: // stretch fill
        fit = BoxFit.fill;
        break;
      case 2: // Centered (original size)
        fit = BoxFit.none;
        break;
      case 3: // Fill the screen (crop to fill, no black borders, fit MX/VLC default look and feel)
        fit = BoxFit.cover;
        break;
      case 4: // 16:9 (lock container ratio + crop and fill in equal proportions, no deformation)
        fit = BoxFit.cover;
        forcedRatio = 16 / 9;
        break;
      case 5: // 4:3
        fit = BoxFit.cover;
        forcedRatio = 4 / 3;
        break;
      case 6: // Customize
        fit = BoxFit.cover;
        forcedRatio = _customAspectRatio;
        break;
      default: // 0 original scale
        fit = BoxFit.contain;
    }

    // When the screen is full screen and the user does not manually switch the zoom, the cover will automatically fill the screen and eliminate the left and right/top and bottom black borders.
    // (Close to MX / VLC FIT_SCREEN look and feel); once the user manually switches through the zoom file, their choice is respected.
    // Note: This behavior has been removed because users expect the original proportions to be maintained when full screen (contain).
    // Instead of automatically cropping and filling. If you need to crop to fill it, you can manually switch to "Fill Screen" mode.
    // Comments are retained to explain historical behavior.

    Widget video = Video(
      controller: controller,
      controls: NoVideoControls,
      fit: fit,
    );
    if (forcedRatio != null) {
      video = Center(
        child: AspectRatio(
          aspectRatio: forcedRatio,
          child: video,
        ),
      );
    }
    return RotatedBox(
      quarterTurns: _rotationTurns,
      child: video,
    );
  }

  /// Get the multi-language prompt word for the current scaling mode
  String _aspectRatioLabel() {
    final l10n = L10n.of(context);
    switch (_aspectRatioMode) {
      case 1:
        return l10n.msg_aspect_fill;
      case 2:
        return l10n.msg_aspect_center;
      case 3:
        return l10n.msg_aspect_fill_screen;
      case 4:
        return l10n.msg_aspect_16_9;
      case 5:
        return l10n.msg_aspect_4_3;
      case 6:
        return '${l10n.msg_aspect_custom} ${_customAspectRatio.toStringAsFixed(2)}';
      default:
        return l10n.msg_aspect_fit;
    }
  }

  /// Switch the scaling ratio and display prompt words
  void _toggleAspectRatio() {
    setState(() {
      _aspectRatioMode = (_aspectRatioMode + 1) % 7;
      _aspectToast = _aspectRatioLabel();
    });
    _aspectToastTimer?.cancel();
    _aspectToastTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _aspectToast = null);
    });
    _showControls();
  }

  /// Display the custom scaling input dialog box
  void _showCustomAspectRatioDialog() {
    final controller = TextEditingController(text: _customAspectRatio.toStringAsFixed(2));
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(L10n.of(context).msg_custom_aspect_ratio),
        content: TextField(
          controller: controller,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(
            hintText: '16:9 = 1.78, 21:9 = 2.33',
            suffixText: ':1',
          ),
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(L10n.of(context).ui_cancel),
          ),
          TextButton(
            onPressed: () {
              final value = double.tryParse(controller.text.replaceAll(',', '.'));
              if (value != null && value > 0.1 && value < 10.0) {
                setState(() {
                  _customAspectRatio = value;
                  _aspectRatioMode = 6;
                  _aspectToast = _aspectRatioLabel();
                });
                PreferencesService.saveVideoCustomAspectRatio(value);
                _aspectToastTimer?.cancel();
                _aspectToastTimer = Timer(const Duration(milliseconds: 1500), () {
                  if (mounted) setState(() => _aspectToast = null);
                });
              }
              Navigator.pop(ctx);
            },
            child: Text(L10n.of(context).ui_confirm),
          ),
        ],
      ),
    );
  }

  // ─── Background playback: reuse audio_service notification bar media controller ─────────────────────────

  /// "Background Playback" menu item: **Switch** - If it is turned on, it will turn off, if it is
  /// not turned on, it will turn on.
  ///
  /// User feedback (2026-09-27): Previously it could only be turned on but not turned off
  /// (`saveVideoBackgroundMode` only wrote true in the entire library), so the menu title was
  /// always highlighted; and one click would directly exit the play page. Now according to the
  /// requirements, it is changed to "switch + do not exit the page".
  Future<void> _toggleBackgroundMode() async {
    if (_isBackgroundMode) {
      _stopBackgroundMode();
    } else {
      await _startBackgroundMode();
    }
  }

  /// Turn on background playback: **Apply for notification permission first** (the system will
  /// directly block media notifications if not granted in Android 13+, and nothing will be
  /// displayed if attached), then hang the current video player to the audio_service, and the
  /// notification bar can play/pause/drag the progress.
  ///
  /// ⚠️ **Never pop the playback page** (2026-09-27 user request): Clicking on background playback
  /// only means "Allow background playback", and the page will stay in place for normal viewing;
  /// whether to leave is determined by the user by pressing the return key. ⚠️ Permission
  /// application and "Is the notification bar really effective" diagnosis reuse
  /// [BackgroundPlayPermission], with the same set of copywriting and judgment as the audio player
  /// - previously the video side failed silently, and the user only saw "It is turned on but there
  /// is nothing in the notification bar" (2026-09-27 user feedback, asking to refer to the audio
  /// player prompt).
  Future<void> _startBackgroundMode() async {
    final path = _currentStreamUrl ?? widget.videoPath;
    if (path.isEmpty) return;

    // When it is not granted, the helper has popped up "Need notification permission... (go to settings)", just give up without attaching
    final granted = await BackgroundPlayPermission.ensureGranted(context);
    if (!granted || !mounted) return;

    await _attachToBackgroundHandler();
    if (!mounted) return;

    // Diagnosis: On some ROM, startForeground does not report an error but the notification is not displayed. It actively detects and prompts
    unawaited(
      BackgroundPlayPermission.diagnose(
        context,
        isActive: () => mounted,
        // Explicit closure (not passing method reference directly): `_attachToBackgroundHandler` now with optional naming
        // Parameters `silent`, use closures to make type matching clear at a glance, without relying on "functions with optional parameters can be assigned to
        // function type with fewer parameters" subtyping rule.
        // silent: The user just got "Entered background playback" in `_startBackgroundMode` in the previous step
        // Tip, this is just the **replacement** after the media notification link is re-initialized, and it will be a repeated prompt if it is played again.
        onReattach: () => _attachToBackgroundHandler(silent: true),
      ),
    );
  }

  /// Really hang the player to the notification bar media controller (**excluding** permission
  /// application and diagnosis).
  ///
  /// It is separated separately because after "media notification link re-initialization is
  /// successful", you need to re-attach it: If you go to `_startBackgroundMode()` again, the
  /// permission application will be re-run and the prompt will be repeated.
  ///
  /// When [silent] is true, the "Entered background playback" prompt will not pop up - it is used
  /// for remounting after **internally rebuilding the player** (such as switching the decoding
  /// mode). It is not that the user actively started background playback, and the dialog prompt
  /// will be inexplicable.
  Future<void> _attachToBackgroundHandler({bool silent = false}) async {
    final handler = getAudioHandler();
    final currentPath = _currentStreamUrl ?? widget.videoPath;
    if (currentPath.isEmpty) return;

    // Background playback maintains the current playback status: if the video is paused, it will be paused and entered into the background, and it will continue to play while it is playing.
    // No longer force player.play() (avoid clicking background play to cause the paused video to be restarted).
    handler.attach(
      player: player,
      queue: [
        MediaItem(
          id: currentPath,
          title: _fileName,
          duration: _duration,
        ),
      ],
      currentIndex: 0,
      // Video background playback does not write the audio "last played" record
      persistAsAudio: false,
      // Mark this session as video: the card at the top of the audio category page ignores the mediaItem and returns it
      // lastPlayedAudio, otherwise the video playback record will be displayed (user feedback 2026-09-27).
      videoSession: true,
      // Video Session Identity = **Source Path** (not the parsed proxy stream URL): Provided
      // `isPlayingSource` Determine whether the same video is played in the background when "repeatedly opening the same video".
      // Avoid attaching repeatedly on each re-entry (see `Z3nF113AudioHandler.videoSourcePath`).
      videoSourcePath: widget.videoPath,
    );
    // ⚠️ Must declare "This page still holds this player": After the page no longer exits automatically, the notification bar
    // "Close" (Z3nF113AudioHandler.stop) or **change to other players** (attach to recycle oldPlayer,
    // For example, "Turn on video background playback while audio is playing in the background") If the player is still destroyed and this page is still using it to decode,
    // It is use-after-free ⇒ CRASH_NATIVE (the Dart side cannot get any stack).
    // Register with player identity to avoid accidentally damaging the player being used on other pages.
    handler.markForegroundHolds(player);
    handler.setSkipCallback(null);
    if (!mounted) return;

    setState(() => _isBackgroundMode = true);
    PreferencesService.saveVideoBackgroundMode(true);
    if (silent) return;
    final l10n = L10n.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          l10n.msg_background_play_active,
          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
        ),
        backgroundColor: Theme.of(context).colorScheme.primary,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  /// Turn off background playback: clear the notification bar media controls and disassociate them,
  /// but **keep the player** - the page is still alive, and playback continues to be the
  /// responsibility of this page (this is exactly what it should be like after the "switch" is
  /// turned off).
  ///
  /// Therefore, `stopNotification()` is reused: it only emit idle + `detach()`, never dispose; and
  /// `stop()` will dispose player - that is the semantics of "completely stopping playback", and is
  /// used in the audio background scene where the page has been destroyed, and it must not be
  /// adjusted here.
  void _stopBackgroundMode() {
    final handler = getAudioHandler();
    handler.setSkipCallback(null);
    handler.stopNotification();
    PreferencesService.saveVideoBackgroundMode(false);
    if (!mounted) return;
    setState(() => _isBackgroundMode = false);
    // You should also give a feedback when you turn it off (user feedback 2026-09-27: There is a prompt when it is turned on, but there is no prompt when it is turned off. You will think that
    // did not take effect). Reuse the same copy key of the audio player msg50c1b248 "Background playback has stopped",
    // 10 languages already exist ⇒ **Zero new copy**.
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(L10n.of(context).msg50c1b248),
        backgroundColor: Colors.blueGrey,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
  }

  /// Wait for the equalizer to be unbound before destroying the player.
  ///
  /// ⚠️ The iron law of sequence: `AudioEqualizerService.detach()` requires `setProperty('af','')`
  /// internally, while `setProperty` of media_kit has internal `await` (waiting for player
  /// initialization) and **does not hold a lock**; once it is concurrent with `player.dispose()`,
  /// mpv ctx may have been released early, and the native call after recovery is use-after-free ⇒
  /// `CRASH_NATIVE` (native segfault, Dart No stack can be obtained on the side, so the crash
  /// forensic report will only write "The system did not provide trace").
  void _disposePlayerAfterEqDetach(Player target) {
    // ⚠️ First invalidate the player statement, and then go to the asynchronous chain of "Unbind equalizer → dispose":
    // Delayed diagnostics in `MpvAudioOutputService` (reading back mpv attributes after 3s/8s) may be holding
    // For this player, they issue **naked native calls**, which are called after destruction, which is use-after-free.
    // ⇒ CRASH_NATIVE (Dart side cannot get the stack). Abandon is their only stopping point.
    MpvAudioOutputService.abandon(target);
    WebdavDebugLog.log(
      '[vp] disposePlayer(#${identityHashCode(target)}): abandon completed',
    );
    unawaited(
      _eqService.detach().whenComplete(() {
        WebdavDebugLog.log(
          '[vp] disposePlayer(#${identityHashCode(target)}): eq has been unbound → call dispose()',
        );
        try {
          target.dispose();
          WebdavDebugLog.log(
            '[vp] disposePlayer(#${identityHashCode(target)}): dispose() has been called',
          );
        } catch (_) {}
      }),
    );
  }

  // ─── Scheduled shutdown ────────────────────────────────────────────────────────

  /// Set a sleep timer to pause playback and exit the player after specified minutes.
  void _setSleepTimer(int minutes) {
    _sleepTimer?.cancel();
    _sleepTimer = Timer(Duration(minutes: minutes), () {
      try {
        player.pause();
      } catch (_) {}
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              L10n.of(context).ui_sleep_timer_end,
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
            ),
            backgroundColor: Colors.deepPurpleAccent,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
        );
        // Close the player interface
        Navigator.of(context).pop();
        setState(() => _sleepTimerMinutes = null);
      }
      _sleepTimer = null;
    });
    setState(() => _sleepTimerMinutes = minutes);
  }

  /// Cancel the sleep timer that has been set.
  void _cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    if (mounted) {
      setState(() => _sleepTimerMinutes = null);
    } else {
      _sleepTimerMinutes = null;
    }
  }

  /// Show scheduled shutdown dialog (15/30/45/60 minutes + cancel)
  void _showSleepTimerDialog() {
    final l10n = L10n.of(context);
    final isTimerActive = _sleepTimer != null && _sleepTimer!.isActive;
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: const Color(0xFF1E1E2E),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        title: Row(
          children: [
            Icon(Broken.timer, color: Colors.deepPurpleAccent),
            const SizedBox(width: 10),
            Text(
              l10n.msg47cab5ae,
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 18),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ...[15, 30, 45, 60].map((mins) => ListTile(
                  title: Text(
                    isTimerActive && _sleepTimerMinutes == mins
                        ? '${l10n.ui_minutes_format(mins)} ✓'
                        : l10n.ui_minutes_format(mins),
                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded, color: Colors.white54),
                  onTap: () {
                    Navigator.pop(context);
                    _setSleepTimer(mins);
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          l10n.ui_sleep_timer_set(mins),
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                        ),
                        backgroundColor: Colors.deepPurpleAccent,
                        behavior: SnackBarBehavior.floating,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                    );
                  },
                )),
            const Divider(color: Colors.white24, height: 1),
            ListTile(
              leading: const Icon(Icons.edit_outlined, color: Colors.white70),
              title: Text(
                l10n.msgf1d4ff50,
                style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
              ),
              trailing: const Icon(Icons.chevron_right_rounded, color: Colors.white54),
              onTap: () {
                Navigator.pop(context);
                _showCustomSleepTimerInput();
              },
            ),
            if (isTimerActive)
              ListTile(
                leading: const Icon(Icons.cancel_outlined, color: Colors.redAccent),
                title: Text(
                  l10n.ui_cancel,
                  style: const TextStyle(color: Colors.redAccent, fontWeight: FontWeight.w500),
                ),
                onTap: () {
                  Navigator.pop(context);
                  _cancelSleepTimer();
                },
              ),
          ],
        ),
      ),
    );
  }

  /// Show custom minutes input dialog (consistent with audio player)
  Future<void> _showCustomSleepTimerInput() async {
    final l10n = L10n.of(context);
    final controller = TextEditingController();
    final minutes = await showDialog<int>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: const Color(0xFF1E1E2E),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        title: Row(
          children: [
            Icon(Broken.timer, color: Colors.deepPurpleAccent),
            const SizedBox(width: 10),
            Text(
              l10n.msg47cab5ae,
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 18),
            ),
          ],
        ),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.number,
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            hintText: l10n.ui_enter_minutes,
            hintStyle: TextStyle(color: Colors.white.withValues(alpha: 0.4)),
            filled: true,
            fillColor: Colors.white.withValues(alpha: 0.05),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(16),
              borderSide: BorderSide.none,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.ui_cancel, style: const TextStyle(color: Colors.white70)),
          ),
          TextButton(
            onPressed: () {
              final value = int.tryParse(controller.text.trim());
              if (value != null && value > 0) {
                Navigator.pop(context, value);
              }
            },
            child: Text(l10n.ui_confirm, style: const TextStyle(color: Colors.deepPurpleAccent, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
    controller.dispose();
    if (minutes != null && mounted) {
      _setSleepTimer(minutes);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            l10n.ui_sleep_timer_set(minutes),
            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
          ),
          backgroundColor: Colors.deepPurpleAccent,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    // System orientation change -> Automatically synchronize full-screen state (system driven, no forced orientation, determined by automatic rotation of the system).
    // Use addPostFrameCallback to avoid directly settingState triggering assertions during build.
    final orientation = MediaQuery.of(context).orientation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _currentOrientation = orientation;
        _syncFullScreenWithOrientation(orientation);
      }
    });
    // Remove the padding in the system gesture/navigation area when full screen to ensure that the video screen is full (eliminate the fixed black border on the left).
    // Used with native edge-to-edge; even if ROM still reports inset, the picture is pushed to the edge of the screen here.
    //
    // Pinch to zoom: The transformation matrix is applied to the entire screen (you can see local details clearly after zooming in and panning).
    // ClipRect prevents the enlarged image from overflowing the playback area.
    final videoBody = ClipRect(
      child: Transform(
        transform: _videoTransform,
        alignment: Alignment.topLeft,
        child: _isFullScreen
            ? MediaQuery.removePadding(
                context: context,
                removeLeft: true,
                removeRight: true,
                removeTop: true,
                removeBottom: true,
                child: _buildVideoSurface(),
              )
            : _buildVideoSurface(),
      ),
    );

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Main Video Surface (supports clockwise rotation + scaling ratio switching)
          videoBody,

          // External subtitles Flutter overlay (font size/position is controlled by slider, 100% effective for all formats)
          if (_subtitleEnabled && _externalCues.isNotEmpty && _activeCueIndex >= 0)
            Positioned.fill(
              child: IgnorePointer(
                child: Align(
                  alignment: Alignment(0.0, (_subtitlePosition / 100 * 2) - 1),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      _externalCues[_activeCueIndex].text,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: _subtitleFontSize,
                        color: Colors.white,
                        fontWeight: FontWeight.w500,
                        backgroundColor: _subtitleNoBackground
                            ? null
                            : Colors.black.withValues(alpha: 0.55),
                        shadows: const [
                          Shadow(
                            offset: Offset(1, 1),
                            blurRadius: 2,
                            color: Colors.black,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),

          // Brightness Dimming Overlay
          IgnorePointer(
            child: Container(
              color: Colors.black.withValues(alpha: 1.0 - _brightness),
            ),
          ),

          // Animated Buffering / Asset Resolution Indicator
          if (_isBuffering || _isResolvingAsset || _isWaitingForCache)
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const VideoLoadingIndicator(),
                  const SizedBox(height: 16),
                  Text(
                    (widget.isRemote && (_isWaitingForCache || _isBuffering)) ? L10n.of(context).ui_caching : '',
                    style: const TextStyle(color: Colors.white70, fontSize: 14),
                  ),
                ],
              ),
            ),

          // Gesture Zones — three zones (refer to NextPlayer):
          // Double-click in the left area to rewind/double-click in the middle area to pause play/double-click in the right area to fast forward;
          // Slide the left and right areas up and down to adjust the brightness/volume (which side to adjust is configured by "Gesture Settings"),
          // The middle area does not respond to ups and downs; the entire area supports horizontal sliding seek, long press to double speed, and two-finger zoom.
          Row(
            children: [
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onDoubleTap: () => _doubleTapSeek(-_doubleTapSeekSeconds),
                  onTap: _toggleControls,
                  onLongPressStart: (_) => _startLongPress(),
                  onLongPressEnd: (_) => _endLongPress(),
                  onScaleStart: (d) => _onScaleStart(d, true),
                  onScaleUpdate: (d) => _onScaleUpdate(d, true),
                  onScaleEnd: _onScaleEnd,
                  child: const SizedBox.expand(),
                ),
              ),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onDoubleTap: _onTogglePlayPause,
                  onTap: _toggleControls,
                  onLongPressStart: (_) => _startLongPress(),
                  onLongPressEnd: (_) => _endLongPress(),
                  onScaleStart: (d) => _onScaleStart(d, null),
                  onScaleUpdate: (d) => _onScaleUpdate(d, null),
                  onScaleEnd: _onScaleEnd,
                  child: const SizedBox.expand(),
                ),
              ),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onDoubleTap: () => _doubleTapSeek(_doubleTapSeekSeconds),
                  onTap: _toggleControls,
                  onLongPressStart: (_) => _startLongPress(),
                  onLongPressEnd: (_) => _endLongPress(),
                  onScaleStart: (d) => _onScaleStart(d, false),
                  onScaleUpdate: (d) => _onScaleUpdate(d, false),
                  onScaleEnd: _onScaleEnd,
                  child: const SizedBox.expand(),
                ),
              ),
            ],
          ),

          // Double Tap Seek Ripple Waves
          if (_showSeekLeft)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: MediaQuery.of(context).size.width * 0.45,
              child: IgnorePointer(
                child: Container(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: Alignment.centerRight,
                      radius: 1.0,
                      colors: [Colors.white.withValues(alpha: 0.2), Colors.transparent],
                    ),
                  ),
                ),
              ),
            ),
          if (_showSeekRight)
            Positioned(
              right: 0,
              top: 0,
              bottom: 0,
              width: MediaQuery.of(context).size.width * 0.45,
              child: IgnorePointer(
                child: Container(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: Alignment.centerLeft,
                      radius: 1.0,
                      colors: [Colors.white.withValues(alpha: 0.2), Colors.transparent],
                    ),
                  ),
                ),
              ),
            ),

          // Animated Seek Badge Overlays
          if (_showSeekLeft)
            Positioned(
              left: 64,
              top: 0,
              bottom: 0,
              child: Center(
                child: VideoSeekIndicator(
                  forward: false,
                  seconds: _seekSeconds,
                ),
              ),
            ),
          if (_showSeekRight)
            Positioned(
              right: 64,
              top: 0,
              bottom: 0,
              child: Center(
                child: VideoSeekIndicator(
                  forward: true,
                  seconds: _seekSeconds,
                ),
              ),
            ),

          // Frame Preview overlay during horizontal drag
          if (_isPreviewDragging)
            Positioned.fill(
              child: Center(
                child: IgnorePointer(
                  child: _buildFramePreview(),
                ),
              ),
            ),

          // Long Press Speed Badge
          if (_isLongPressSpeed)
            Positioned(
              left: 0,
              right: 0,
              child: SafeArea(
                top: !_isFullScreen,
                bottom: false,
                child: Padding(
                  padding: const EdgeInsets.only(top: 60),
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.75),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: Colors.white.withValues(alpha: 0.2), width: 1),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Broken.forward, color: Colors.deepPurpleAccent.shade100, size: 20),
                          const SizedBox(width: 8),
                          Text(
                            L10n.of(context).msg_speed_2x,
                            style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),

          // Vertical Volume & Brightness Pill Sliders
          if (_showVolumeSlider)
            Positioned(
              left: 36,
              top: 0,
              bottom: 0,
              child: Center(
                child: VerticalSliderWidget(
                  value: _isMuted ? 0.0 : _volume,
                  icon: _isMuted || _volume == 0
                      ? Broken.volume_slash
                      : _volume > 0.5
                          ? Broken.volume_high
                          : Broken.volume_low,
                  label: L10n.of(context).volume,
                ),
              ),
            ),
          if (_showBrightnessSlider)
            Positioned(
              right: 36,
              top: 0,
              bottom: 0,
              child: Center(
                child: VerticalSliderWidget(
                  value: _brightness,
                  icon: Broken.sun_1,
                  label: L10n.of(context).editor_brightness,
                ),
              ),
            ),

          // Aspect Ratio Toggle Toast
          if (_aspectToast != null)
            Positioned(
              left: 0,
              right: 0,
              child: SafeArea(
                top: !_isFullScreen,
                bottom: false,
                child: Padding(
                  padding: const EdgeInsets.only(top: 60),
                  child: Center(
                    child: IgnorePointer(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.75),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: Colors.white.withValues(alpha: 0.2), width: 1),
                        ),
                        child: Text(
                          _aspectToast!,
                          style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),

          // Modular Controls Overlay
          // The control bar body remains hidden when locked (only the unlock button on the main page is responsible for calling/unlocking it)
          AnimatedOpacity(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOut,
            opacity: (_controlsVisible && !_isLocked) ? 1.0 : 0.0,
            child: IgnorePointer(
              ignoring: !_controlsVisible || _isLocked,
              child: FadeTransition(
                opacity: _controlsOpacity,
                child: IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      VideoControlsOverlay(
                    title: _fileName,
                    isPlaying: _isPlaying,
                    position: _position,
                    duration: _duration,
                    sliderValue: _sliderValue,
                    playbackSpeed: _playbackSpeed,
                    isFullScreen: _isFullScreen,
                    isLocked: _isLocked,
                    isMuted: _isMuted,
                    repeatMode: _playbackMode,
                    rotationTurns: _rotationTurns,
                    aspectRatioMode: _aspectRatioMode,
                    onChanged: (v) => setState(() => _sliderValue = v),
                    onChangeStart: (_) {
                      _isSeeking = true;
                      _hideTimer?.cancel();
                    },
                    onChangeEnd: (v) {
                      _isSeeking = false;
                      player.seek(Duration(milliseconds: v.toInt()));
                      _startHideTimer();
                    },
                    onPlayPause: () => player.playOrPause(),
                    onRewind: () {
                      player.seek(_position - const Duration(seconds: 10));
                      _showControls();
                    },
                    onFastForward: () {
                      player.seek(_position + const Duration(seconds: 10));
                      _showControls();
                    },
                    onPrevious: (_effectivePlaylist != null || widget.assetPlaylist != null) && _currentIndex > 0 ? _onPrevious : null,
                    onNext: (_effectivePlaylist != null || widget.assetPlaylist != null) && _currentIndex + 1 < (_effectivePlaylist?.length ?? widget.assetPlaylist?.length ?? 0) ? _onNext : null,
                    onToggleFullScreen: _toggleFullScreen,
                    onSelectSpeed: (v) {
                      setState(() => _playbackSpeed = v);
                      player.setRate(v);
                      PreferencesService.saveVideoPlaybackSpeed(v);
                      _showControls();
                    },
                    onToggleLock: () {
                      setState(() => _isLocked = !_isLocked);
                      if (_isLocked) {
                        // Hide the control bar after locking, leaving only the middle unlock button on the left
                        _hideControls();
                      } else {
                        _showControls();
                      }
                    },
                    onToggleMute: () {
                      if (_isMuted) {
                        final target = _volumeBeforeMute > 0 ? _volumeBeforeMute : 0.5;
                        _setSystemVolume(target);
                        PreferencesService.saveVideoVolume(target);
                        setState(() {
                          _volume = target;
                          _isMuted = false;
                        });
                      } else {
                        _volumeBeforeMute = _volume > 0 ? _volume : 0.5;
                        _setSystemVolume(0);
                        setState(() {
                          _volume = 0;
                          _isMuted = true;
                        });
                      }
                      _showControls();
                    },
                    onToggleRepeat: _cyclePlaybackMode,
                    onRotate: () {
                      setState(() => _rotationTurns = (_rotationTurns + 1) % 4);
                      _showControls();
                    },
                    onToggleAspectRatio: _toggleAspectRatio,
                    onCustomAspectRatio: _showCustomAspectRatioDialog,
                    onAddSubtitle: _addSubtitle,
                    onSubtitleSettings: _showSubtitleSettings,
                    onEqualizer: _showEqualizerDialog,
                    onToggleSubtitle: _toggleSubtitle,
                    onSelectAudioTrack: _showAudioTrackSelector,
                    onSelectSubtitleTrack: _showSubtitleTrackSelector,
                    onOpenPlaylist: _showPlaylist,
                    onBackground: _toggleBackgroundMode,
                    onSleepTimer: _showSleepTimerDialog,
                    subtitleEnabled: _subtitleEnabled,
                    subtitlePath: _subtitlePath,
                    hasAudioTracks: _availableAudioTracks.length > 2,
                    hasSubtitleTracks: _availableSubtitleTracks.length > 2,
                    onInteract: _showControls,
                    useHardwareDecode: _useHardwareDecode,
                    onToggleHwdec: () => _switchHwdec(!_useHardwareDecode),
                    progressAlwaysShow: _alwaysShowProgress,
                    onToggleProgressAlwaysShow: () {
                      setState(() => _alwaysShowProgress = !_alwaysShowProgress);
                      PreferencesService.saveVideoProgressAlwaysShow(_alwaysShowProgress);
                    },
                    isBackgroundActive: _isBackgroundMode,
                    onPlaybackInfo: _showPlaybackInfo,
                    onGestureSettings: _showGestureSettingsSheet,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),

          // Pinch to zoom "Restore screen" button:
          // Displayed when the screen is zoomed/panned and non-immersive (control bar visible, unlocked), centered on the right
          if (_isVideoZoomed && _controlsVisible && !_isLocked)
            Positioned(
              right: 12,
              top: 0,
              bottom: 0,
              child: SafeArea(
                top: !_isFullScreen,
                bottom: !_isFullScreen,
                child: Center(
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: _resetVideoZoom,
                      borderRadius: BorderRadius.circular(20),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.6),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(
                              color: Colors.white.withValues(alpha: 0.2)),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.filter_center_focus,
                                color: Colors.white, size: 16),
                            const SizedBox(width: 6),
                            Text(
                              L10n.of(context).video_reset_zoom,
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 12),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),

          // Permanent thin progress bar: When "Permanent progress bar" is turned on and unlocked, a draggable thin progress bar remains at the bottom when the control bar is hidden.
          // Note: Positioned must be a direct child of Stack to participate in positioning; if it is nested in
          // IgnorePointer/AnimatedOpacity will degenerate into ordinary children and be replaced by Stack(fit:expand)
          // Fill the entire screen, causing the bottom gradient mask to stretch into a full-screen translucent mask.
          if (_alwaysShowProgress && !_isLocked)
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOut,
                opacity: _controlsVisible ? 0.0 : 1.0,
                child: IgnorePointer(
                  ignoring: _controlsVisible,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: [Colors.black54, Colors.transparent],
                      ),
                    ),
                    child: SafeArea(
                      top: false,
                      bottom: !_isFullScreen,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  _formatDuration(_position),
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.9),
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                Text(
                                  _formatDuration(_duration),
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.9),
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          SliderTheme(
                            data: SliderTheme.of(context).copyWith(
                              trackHeight: 3.0,
                              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                              activeTrackColor: Theme.of(context).colorScheme.primary,
                              inactiveTrackColor: Colors.white.withValues(alpha: 0.25),
                              thumbColor: Theme.of(context).colorScheme.primary,
                              overlayColor: Theme.of(context).colorScheme.primary.withValues(alpha: 0.3),
                            ),
                            child: Slider(
                              value: _duration.inMilliseconds > 0
                                  ? _sliderValue.clamp(0.0, _duration.inMilliseconds.toDouble())
                                  : 0.0,
                              max: _duration.inMilliseconds > 0
                                  ? _duration.inMilliseconds.toDouble()
                                  : 1.0,
                              onChangeStart: (_) {
                                _isSeeking = true;
                                _hideTimer?.cancel();
                              },
                              onChanged: (v) => setState(() => _sliderValue = v),
                              onChangeEnd: (v) {
                                _isSeeking = false;
                                player.seek(Duration(milliseconds: v.toInt()));
                                _startHideTimer();
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),

          // Lock button - middle left
          // Completely follows the control bar to appear and hide: when the control bar is hidden after locking, the buttons are hidden simultaneously, entering immersive playback
          // When locked, click the screen to call up the unlock button (the control bar body is still hidden), click to unlock and restore the control bar.
          Positioned(
            left: 12,
            top: 0,
            bottom: 0,
            child: SafeArea(
              top: !_isFullScreen,
              bottom: !_isFullScreen,
              child: Center(
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeOut,
                  opacity: _controlsVisible ? 1.0 : 0.0,
                  child: IgnorePointer(
                    ignoring: !_controlsVisible,
                    child: GestureDetector(
                      onTap: () {
                        setState(() => _isLocked = !_isLocked);
                        if (_isLocked) {
                          _hideControls();
                        } else {
                          _showControls();
                        }
                      },
                      child: Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.5),
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: _isLocked
                                ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.7)
                                : Colors.white.withValues(alpha: 0.25),
                            width: 1.2,
                          ),
                        ),
                        child: Icon(
                          _isLocked ? Broken.unlock : Broken.lock,
                          color: _isLocked
                              ? Theme.of(context).colorScheme.primary
                              : Colors.white,
                          size: 19,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
