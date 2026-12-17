import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:path_provider/path_provider.dart';
import 'package:audio_service/audio_service.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';
import 'package:path/path.dart' as p;
import '../../../core/icon_fonts/broken_icons.dart';
import '../../../core/utils.dart';
import '../../../services/audio_background_handler.dart';
import '../../../services/background_play_permission.dart';
import '../../../services/desktop_lyric_service.dart';
import '../../../services/desktop_lyric_controller.dart';
import '../../../services/preferences_service.dart';
import '../../../services/lyric_animation_style.dart';
import '../../../services/embedded_lyrics_service.dart';
import '../../../services/lyric_parser.dart';
import '../../../services/lyric_search_service.dart';
import '../../../services/remote_streaming_service.dart';
import '../../../services/network_connections_service.dart';
import '../../../services/audio_equalizer_service.dart';
import '../../../services/mpv_audio_output_service.dart';
import '../../../providers/file_manager_provider.dart';
import '../../../providers/media_provider.dart';
import '../internal_file_picker_screen.dart';
import 'audio_artwork_widget.dart';
import 'audio_waveform_widget.dart';
import 'marquee_text_widget.dart';
import 'audio_controls_widget.dart';
import 'audio_queue_sheet.dart';
import 'audio_particles_widget.dart';
import 'lyric_settings_page.dart';
import 'lyric_color_picker_dialog.dart';
import 'lyric_style_dropdown.dart';
import 'lyrics_view_widget.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

class AudioPlayerScreen extends StatefulWidget {
  final String audioPath;
  final String title;
  final String artist;
  final List<SongModel>? allSongs;
  final int initialIndex;
  final bool isRemote;
  final Player? existingPlayer;
  /// Whether to play directly when entering the venue. Defaults to false (keep old behavior:
  /// click-to-play from file list). Use the "Continue Playing" card on the category page to open
  /// the **paused** playback page (stop at the memory progress, no sound will be played
  /// automatically).
  final bool startPaused;

  const AudioPlayerScreen({
    super.key,
    required this.audioPath,
    required this.title,
    this.artist = '',
    this.allSongs,
    this.initialIndex = 0,
    this.isRemote = false,
    this.existingPlayer,
    this.startPaused = false,
  });

  @override
  State<AudioPlayerScreen> createState() => _AudioPlayerScreenState();
}

class _AudioPlayerScreenState extends State<AudioPlayerScreen>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  late final Player player;

  bool isPlaying = false;
  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  bool isSeeking = false;
  bool isBuffering = false;
  bool _isWaitingForCache = false;
  Timer? _cacheCheckTimer;

  // Sleep timer
  Timer? _sleepTimer;
  int? _sleepTimerMinutes;
  DateTime? _sleepTimerEndTime;

  late int _currentIndex;

  /// The playback queue actually used by this page.
  ///
  /// Usually equal to `widget.allSongs`; but when **reusing the background playback session**, it
  /// will be overwritten by the original queue saved in the handler (see [_adoptBackgroundQueue]) -
  /// because the caller often cannot get the original queue when rebuilding this page (only "the
  /// current song" is obtained when entering from the notification bar; "continue playing" on the
  /// category page gives "full audio list"), if not corrected, "the next song jumps outside the
  /// playlist" + "the playlist is found to have changed after maximizing" (user feedback issue
  /// #34).
  late List<SongModel> _songs;
  List<SongModel> get _allSongs => _songs;
  SongModel? get _currentSong =>
      _allSongs.isEmpty ? null : _allSongs[_currentIndex];

  String get _currentTitle => _currentSong?.title ?? widget.title;
  String get _currentArtist => _currentSong?.artist ?? widget.artist;
  int get _currentId => _currentSong?.id ?? 0;
  String get _currentPath => _currentSong?.data ?? widget.audioPath;

  /// Returns the artist name used for interface display, empty value / "unknown" / use label
  /// fallback when interface placeholder copy.
  String _getDisplayArtist() {
    final artist = _currentArtist;
    final unknownLabel = L10n.of(context).msg5e32276d;
    // The category page will replace the missing artist with l10n placeholder copy and then pass it in (such as "Unknown Artist").
    // isUnknownArtist only recognizes the English unknown and must be recognized together, otherwise the label fallback will never be triggered.
    if (FileUtils.isUnknownArtist(artist) || artist.trim() == unknownLabel) {
      // MediaStore/Playback entry missing artist: fallback to reading the audio file's own tag
      // (Lazy triggering once, session-level caching; it will take effect in the next build after parsing setState is completed).
      final fallback = _tagArtistFallback;
      if (fallback != null) return fallback;
      _scheduleArtistTagResolve();
      return unknownLabel;
    }
    return artist;
  }

  // ── Artist tag fallback (when the MediaStore is not included/the playback entry is missing the artist) ──

  /// Session-level cache: Path → Tag Artist ('' means it has been checked and has no tags to avoid
  /// repeated reading of the file).
  static final Map<String, String> _artistTagCache = <String, String>{};
  bool _resolvingArtistTags = false;

  /// Tag fallback artist for the current song; returns null if cache misses or is empty.
  String? get _tagArtistFallback {
    final path = _currentPath;
    if (path.isEmpty) return null;
    final cached = _artistTagCache[path];
    return (cached != null && cached.isNotEmpty) ? cached : null;
  }

  /// The background isolate reads the ID3/Vorbis/M4A/APE artist tag of the current song. Only local
  /// randomly readable paths are processed; remote:// / http / content:// is skipped directly.
  void _scheduleArtistTagResolve() {
    var path = _currentPath;
    // Occasionally SongModel.data in the playback queue is empty/is URI, and falls back to the entry path.
    if (path.isEmpty || !path.startsWith('/')) path = widget.audioPath;
    if (path.isEmpty ||
        path.startsWith('http') ||
        path.startsWith('remote://') ||
        path.startsWith('content://') ||
        _artistTagCache.containsKey(path) ||
        _resolvingArtistTags) {
      return;
    }
    _resolvingArtistTags = true;
    _resolveArtistTags(path);
  }

  Future<void> _resolveArtistTags(String path) async {
    try {
      final tags =
          await Isolate.run(() => EmbeddedLyricsService.readTagsSync(path));
      _applyArtistTags(path, tags);
    } catch (e) {
      // If parsing in the isolate fails due to dependency graph/platform channel differences, the main isolate will directly retry.
      debugPrint('[EmbeddedTags] isolate failed, main thread retry: $e');
      try {
        _applyArtistTags(path, EmbeddedLyricsService.readTagsSync(path));
      } catch (_) {
        _artistTagCache[path] = '';
      }
    } finally {
      _resolvingArtistTags = false;
    }
  }

  /// Write the artist tag cache and refresh the interface; [tags] is null to indicate that there is
  /// indeed no tag.
  void _applyArtistTags(String path, ({String? title, String? artist})? tags) {
    _artistTagCache[path] = tags?.artist ?? '';
    debugPrint('[EmbeddedTags] path=$path artist=${tags?.artist} title=${tags?.title}');
    if (mounted) setState(() {});
  }

  /// Returns the album name used for interface display. If empty, use l10n translation.
  String _getDisplayAlbum() {
    final album = _currentSong?.album ?? '';
    if (album.isEmpty) {
      return L10n.of(context).ui_single;
    }
    return album;
  }

  // Animations
  late AnimationController _fadeController;
  late Animation<double> _fadeAnim;

  // Modes & Audio FX
  int _repeatMode = 0; // 0=none, 1=one, 2=all
  double _playbackSpeed = 1.0;
  double _pitch = 1.0;

  // Playback mode: 0=sequential, 1=list loop, 2=single loop, 3=shuffle
  int _playbackMode = 0;

  // Shuffle
  bool _isShuffled = false;
  late List<int> _shuffleQueue; // shuffled indices of _allSongs
  int _shufflePos = 0; // current position in _shuffleQueue

  // Background playback
  bool _isBackgroundMode = false;
  // Mark that the user has jumped to the system settings to request notification permission, and wait to recheck when returning to the application.
  bool _backgroundPlayPendingPermission = false;

  // Lyrics display mode: 0=off, 1=single line, 2=multi-line inline, 3=full screen (immersive, effective on this page)
  int _lyricsDisplayMode = 2;

  /// Immersive full-screen state (display mode 3): **No more independent full-screen routing**,
  /// just hide all the playback control/waveform/top bar/bottom buttons on this page, leaving only
  /// the lyrics and background.
  ///
  /// Interaction:
  /// - System return key = exit full screen and return to half screen display (without exiting the player page, see build
  /// `PopScope`; Press Return again to exit the player);
  /// - Click on a blank space to restore the entire UI (interactive), click again or automatically restart after 2 seconds of no operation
  /// Hide; if the control (previous song/next song/drag progress, etc.) is operated within these 2 seconds, it will be postponed to 1 second later;
  /// - Background gradients and particle animations are always preserved.
  bool _immersive = false;

  /// Whether the UI is temporarily visible in immersive state (see [_immersive]).
  bool _immersiveChromeVisible = false;

  /// Auto-hide timer for immersive UI (click blank to bring up 2 seconds; operate controls for 1
  /// second).
  Timer? _immersiveChromeTimer;

  // lyrics
  List<LyricLine>? _lyrics;
  bool _isLoadingLyrics = false;
  int _lyricsLoadGeneration = 0; // Prevent lyrics loading race condition
  bool _lyricsWerePlaceholder = false; // Display multi-language prompts when detecting lyrics as placeholder text
  /// The reason why the embedded lyrics are not found (used for real-machine troubleshooting,
  /// displayed below the "Lyrics Not Found" card).
  String? _lyricDiag;

  /// Song paths that have tried "Automatically download lyrics online": Only try each song once in
  /// this session to avoid repeatedly opening the search interface when switching back and forth
  /// between songs (and avoid retrying every time you switch to songs that cannot be found).
  final Set<String> _autoLyricTried = <String>{};

  /// The overall offset of effective lyrics (milliseconds): single coverage takes priority,
  /// otherwise global value. Positive value = lyrics are delayed, negative value = lyrics are
  /// advanced; see [_lyricPosition].
  int _lyricOffsetMs = 0;

  // Desktop lyrics floating window
  bool _desktopLyricEnabled = false;
  LyricAnimationStyle _lyricStyle = LyricAnimationStyle.mixed;
  // Mark that the user has jumped to the system settings to request floating window permission, and wait to recheck when returning to the application.
  bool _desktopLyricPendingPermission = false;
  StreamSubscription<void>? _desktopLyricClickSub;

  /// Player event subscription (playing/position/duration/completed/buffering).
  ///
  /// ⚠️ Must be saved explicitly and canceled when the page is destroyed: **The player will not be
  /// destroyed when this page is destroyed in background play mode** (music must continue to play),
  /// and the reused player will survive for a long time. ⇒ Repeatedly entering and exiting the play
  /// page (returning from the notification bar, returning from the audio category page "continue
  /// playing" are all reuse branches) will continue to superimpose subscriptions on the same
  /// player. Although the callback of the old State is blocked by `mounted` and will not crash,
  /// each event still has to be run in vain, and the old State, together with its closure, lyrics,
  /// and queue snapshots cannot be recycled (implicit memory growth).
  final List<StreamSubscription<dynamic>> _playerSubs =
      <StreamSubscription<dynamic>>[];

  // Remote streaming
  String? _currentStreamUrl; // Proxy for current remote streaming URL

  /// Have you played the first song?
  ///
  /// Used to distinguish the two timings of entering [_openTrack], "first opening" and "playlist
  /// switching": The first stream is pre-created by the caller (`FileManagerProvider`) and placed
  /// in `widget.audioPath`; when switching songs, the player needs to press
  /// `remote://{connId}|{path}` to create the stream. Failure to distinguish will result in
  /// repeated stream creation for the first time, and the caller's session will never be stopped
  /// (continuous background downloading).
  bool _firstTrackOpened = false;

  // Playback progress memory
  bool _hasSeekedToSavedPosition = false;
  Timer? _positionSaveTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final q = _sameSourceQueue(
      widget.allSongs ?? const <SongModel>[],
      widget.initialIndex,
      widget.isRemote || _isRemoteLike(widget.audioPath),
    );
    _songs = q.songs;
    _currentIndex = q.index;
    _isBackgroundMode = PreferencesService.getAudioBackgroundPlay();
    _desktopLyricEnabled = PreferencesService.getDesktopLyricEnabled();
    _lyricStyle = LyricAnimationStyle.fromName(
        PreferencesService.getLyricAnimationStyleName());
    _lyricsDisplayMode = PreferencesService.getLyricsDisplayMode();

    // Desktop lyrics floating window: Register MethodChannel and click callback
    DesktopLyricService.instance.ensureInitialized();
    _desktopLyricClickSub =
        DesktopLyricService.instance.onLyricClick.listen((_) {
      if (!mounted) return;
      if (isPlaying) {
        player.pause();
      } else {
        player.play();
      }
    });

    _fadeController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 400),
    );
    _fadeAnim = CurvedAnimation(parent: _fadeController, curve: Curves.easeIn);
    _fadeController.forward();

    // MUST enable pitch in PlayerConfiguration for runtime pitch control
    // Prioritize reuse of existing players: widget.existingPlayer > handler player playing in the background
    if (widget.existingPlayer != null) {
      // Reuse the existing player in background playback and keep the current playback state from disconnecting
      player = widget.existingPlayer!;
      // ⚠️ The queue must be corrected first before generating random order: otherwise _shuffleQueue will be generated in the wrong length/order
      _adoptBackgroundQueue();
      _shuffleQueue = List.generate(_allSongs.length, (i) => i);
      _initListeners();
      setState(() {
        isPlaying = player.state.playing;
        position = player.state.position;
        duration = player.state.duration;
      });
      _hasSeekedToSavedPosition = true; // Already playing, no longer seeking to the memory position
      _loadLyrics();
      if (_isBackgroundMode) {
        getAudioHandler().setSkipCallback(_onBackgroundSkip);
        _updateBackgroundItem();
      }
      // ⚠️ To reuse an existing player, you will not go through configureBeforeOpen in the else branch below.
      // The gear will be completely disabled (exactly this path back from the playlist/notification bar). Top up with a heat application.
      _applyAudioOutputToReusedPlayer('audio-reuse');
    } else if (_isBackgroundMode &&
        getAudioHandler().hasActivePlayer &&
        // ⚠️ Exclude the video background session: The video player is hung in the handler. Using it to play audio will cause
        // The UI and playback status are completely misaligned (user feedback on the same origin issue on 2026-09-27).
        !getAudioHandler().videoSession) {
      // First take a snapshot of "the track path requested by the caller to play": _adoptBackgroundQueue() below will use the background
      // The old session's queue and subscript overwrite _songs/_currentIndex so that _currentPath points to the background playing
      // The old song A - the comparison of "whether the clicked song is a new song" will always be equal, and the new song will never be played (user feedback:
      // After turning on background playback, go back to the file list and click other audios, and the player will still play the old songs).
      // The id of _buildMediaItem has the same origin as SongModel.data / widget.audioPath and can be directly determined.
      final String requestedPath =
          (widget.allSongs != null && widget.allSongs!.isNotEmpty)
              ? widget
                    .allSongs![_safeIndex(
                      widget.initialIndex,
                      widget.allSongs!.length,
                    )]
                    .data
              : widget.audioPath;
      final bool switchToRequested =
          getAudioHandler().currentPath != requestedPath;

      // Return from the notification bar during background playback: reuse the player of the handler to avoid creating a new one that will cause the UI to be disconnected from the playback status
      player = getAudioHandler().currentPlayer!;
      if (switchToRequested) {
        // The user clicked another song: the queue is based on the one passed in by the caller (if not passed, the single page will be used).
        // Let _currentSong/_currentPath point to the new song - the old queue in the background cannot be used.
        // Otherwise, _openTrack will still parse old songs.
        final q = _sameSourceQueue(
          widget.allSongs ?? const <SongModel>[],
          widget.initialIndex,
          widget.isRemote || _isRemoteLike(widget.audioPath),
        );
        _songs = q.songs;
        _currentIndex = q.index;
      } else {
        // ⚠️ When coming in from the notification bar, the caller **does not pass allSongs** and must use the handler's snapshot to fill the queue.
        // Otherwise, the playlist is empty and the song switching/next song will be messed up (issue #34). Also earlier than random order generation.
        _adoptBackgroundQueue();
      }
      _shuffleQueue = List.generate(_allSongs.length, (i) => i);
      _initListeners();
      setState(() {
        isPlaying = player.state.playing;
        // Clear the instantaneous progress of old songs when switching songs to prevent the old progress from flashing on the interface before opening a new song.
        position = switchToRequested ? Duration.zero : player.state.position;
        duration = switchToRequested ? Duration.zero : player.state.duration;
      });
      _hasSeekedToSavedPosition = true;
      // Re-establish the skip callback (cleared when dispose) to ensure that the notification bar can still synchronize the UI when switching songs.
      getAudioHandler().setSkipCallback(_onBackgroundSkip);
      if (switchToRequested) {
        // Open the new song clicked by the user (the lyrics will be loaded internally, lastPlayedAudio will be written and open will be played)
        _openTrack(play: !widget.startPaused);
        // Rebuild the background session with a new queue: the notification bar will switch to the previous/next song according to the new queue.
        // It is safe to call attach repeatedly on the same player (see handler attach comment).
        _startBackgroundMode();
      } else {
        _loadLyrics();
        _updateBackgroundItem();
      }
      // Same as above: The background player reuse path must also be applied once.
      _applyAudioOutputToReusedPlayer('audio-reuse-bg');
    } else {
      player = Player(
        configuration: const PlayerConfiguration(
          bufferSize: 16 * 1024 * 1024,
          pitch: true,
        ),
      );
      MpvAudioOutputService.notePlayerCreated(player, 'audio-init');
      _shuffleQueue = List.generate(_allSongs.length, (i) => i);
      _initListeners();
      // Override media_kit hardcoded network-timeout=5s to give remote streaming enough time
      () async {
        try {
          final platform = player.platform;
          if (platform is NativePlayer) {
            // Audio output (AO candidate chain + audio session id) configuration: must be completed before open,
            // mpv only reads these options when initializing the audio output chain. ⚠️ media_kit on Android devices
            // By default, ao is written as a single value opensles, so the "mode" determines the candidate chain order.
            // It's not "should I use OpenSL ES?" See the notes within the service for details.
            await MpvAudioOutputService.configureBeforeOpen(
              player,
              mode: PreferencesService.getAudioOutputMode(),
              tag: 'audio',
            );
            await platform.setProperty('network-timeout', '60');
            await platform.setProperty('cache-secs', '10');
          }
        } catch (e) {
          debugPrint('Failed to set audio network-timeout: $e');
        }
        // Collect audio output diagnosis once after starting broadcast: read back the **actually effective** AO (current-ao,
        // Instead of candidate list echo) + mpv own log + Replicate RJ’s hanging sound effect self-test.
        // Only generated when diagnostic logging is enabled (otherwise it is returned directly internally, with zero overhead).
        MpvAudioOutputService.schedulePlaybackDiagnostics(player, 'audio');
        _openTrack(play: !widget.startPaused);
      }();
      if (_isBackgroundMode) {
        _startBackgroundMode();
      }
    }

    // Restore the last selected play mode
    _playbackMode = PreferencesService.getAudioPlaybackMode();
    _applyPlaybackMode(_playbackMode);

    // Save playback progress regularly
    _positionSaveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted && position.inMilliseconds > 0) {
        PreferencesService.savePlaybackPosition(_currentPath, position.inMilliseconds);
      }
    });

    // If desktop lyrics were enabled in the last session, restore the floating window display.
    if (_desktopLyricEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showDesktopLyricIfEnabled();
      });
    } else if (DesktopLyricController.instance.isRunning) {
      // Controller is running, indicating that desktop lyrics are turned on (may be resumed from background playback), synchronization switch status
      setState(() => _desktopLyricEnabled = true);
    }
  }

  /// Converge [index] to the legal range of [len] (`_currentSong` is directly accessed by
  /// subscript, and RangeError will be thrown when crossing the boundary).
  int _safeIndex(int index, int len) {
    if (len <= 0 || index < 0) return 0;
    return index >= len ? len - 1 : index;
  }

  /// Whether the path belongs to "remote/streaming": `remote://` virtual path, or the playback
  /// address obtained from stream creation.
  static bool _isRemoteLike(String path) =>
      MediaProvider.isRemotePath(path) ||
      path.startsWith('http://') ||
      path.startsWith('https://');

  /// Convergence the queue into a batch with the same origin as the current track, and keep the
  /// current track subscript.
  ///
  /// Why is it needed: The `allSongs` given by the caller may be a union list
  /// (`MediaProvider.audios` on the media category page contains both local scan results and custom
  /// remote paths). If you directly complete the list and queue it up, the message "Play local
  /// songs, but remote audio is mixed in the play queue" - remote items need to be created
  /// separately to play. Clicking them in the local queue will result in "no response/jumping
  /// elsewhere".
  ///
  /// ⚠️ After filtering, the subscript will be moved forward as a whole, so it must be recalculated
  /// according to the path of the current track, and the subscript given by the caller cannot be
  /// used. When it is determined that the path shape is inconsistent with the caller's (the current
  /// track is filtered out), it will be returned to the original queue - it is better to let it go
  /// than to let the playlist become empty.
  ({List<SongModel> songs, int index}) _sameSourceQueue(
    List<SongModel> src,
    int index,
    bool wantRemote,
  ) {
    if (src.isEmpty) return (songs: src, index: 0);
    final safe = _safeIndex(index, src.length);
    final current = src[safe].data;
    final kept = src.where((s) => _isRemoteLike(s.data) == wantRemote).toList();
    if (kept.isEmpty) return (songs: src, index: safe);
    final i = kept.indexWhere((s) => s.data == current);
    if (i < 0) return (songs: src, index: safe);
    return (songs: kept, index: i);
  }

  /// When reusing the background playback session, use the **original queue** saved by the handler
  /// to correct the queue and current subscript of this page.
  ///
  /// It is only called when "this page reuses the current player in the handler": at this time, the
  /// real playing queue in the background is in the handler (`audioSongQueue`), and the
  /// `widget.allSongs` passed in by the caller may be **another list** - when coming in from the
  /// notification bar, `main.dart` is not passed at all (`allSongs` is null, and the list is
  /// directly emptied); when coming in from the audio category page "Continue Playing", it is
  /// called `MediaProvider.audios` (**Full** audio list, not the original folder). Without
  /// correction, "the next song is outside the playlist after minimizing" + "the playlist is found
  /// to have changed after maximizing" (user feedback issue #34).
  void _adoptBackgroundQueue() {
    final handler = getAudioHandler();
    // The queue of video sessions has nothing to do with this page (at this time, the mediaItem contains videos)
    if (handler.videoSession) return;
    final q = handler.audioSongQueue;
    if (q == null || q.isEmpty) return;
    final curId = handler.currentMediaItem?.id;
    if (curId == null) return;
    final idx = q.indexWhere((s) => s.data == curId);
    // When the current playback item is not in this queue (for example, the proxy address of the remote stream does not match the queue item), it will not be forcibly replaced.
    // Keep the list given by the caller to avoid losing the playback position.
    if (idx < 0) return;
    // Also do a same-origin convergence: This snapshot may come from an old session in the "union list" era, and it will be used directly.
    // Mix remote audio back into the local track's playback queue (see [_sameSourceQueue]).
    final same = _sameSourceQueue(q, idx, _isRemoteLike(curId));
    _songs = same.songs;
    _currentIndex = same.index;
  }

  void _initListeners() {
    // Idempotent: When calling the same State repeatedly (or reusing another player), remove the old subscription first to avoid superposition.
    _cancelPlayerSubs();
    _playerSubs.add(
      player.stream.playing.listen((playing) {
        if (!mounted) return;
        setState(() => isPlaying = playing);
      }),
    );
    _playerSubs.add(
      player.stream.position.listen((p) {
        if (!mounted || isSeeking) return;
        setState(() => position = p);
        // Desktop lyrics are independently monitored and updated by DesktopLyricController. Only inline lyrics are updated here.
        _updateDesktopLyric();
      }),
    );
    _playerSubs.add(
      player.stream.duration.listen((d) {
        if (!mounted) return;
        setState(() => duration = d);
        // After the duration is obtained for the first time, the last playback progress is restored.
        if (!_hasSeekedToSavedPosition && d > Duration.zero) {
          _hasSeekedToSavedPosition = true;
          final savedMs = PreferencesService.getPlaybackPosition(_currentPath);
          if (savedMs != null && savedMs > 1000) {
            final savedPos = Duration(milliseconds: savedMs);
            // Make sure the saved progress does not exceed the total duration and is at least 3 seconds from the end
            if (savedPos < d - const Duration(seconds: 3)) {
              player.seek(savedPos);
            }
          }
        }
        if (_isBackgroundMode) {
          _updateBackgroundItem();
        }
      }),
    );
    _playerSubs.add(
      player.stream.completed.listen((completed) {
        if (!completed || !mounted) return;
        _onTrackComplete();
      }),
    );
    _playerSubs.add(
      player.stream.buffering.listen((buffering) {
        if (!mounted) return;
        setState(() => isBuffering = buffering);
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

  void _onTrackComplete() {
    if (_repeatMode == 1) {
      // single loop
      player.seek(Duration.zero);
      player.play();
    } else if (_repeatMode == 2 || _isShuffled) {
      // List loop/random play: keep playing
      _playNext();
    } else if (_allSongs.isNotEmpty) {
      // List playback: Play to the last song in sequence and stop
      if (_currentIndex < _allSongs.length - 1) {
        _playNext();
      } else {
        player.seek(Duration.zero);
        player.pause();
      }
    }
  }

  void _openTrack({bool play = true}) async {
    // Reset progress recovery mark
    _hasSeekedToSavedPosition = false;
    // Save the currently playing audio information (used to resume playback from the category page)
    PreferencesService.saveLastPlayedAudio(_currentPath, _currentTitle, _currentArtist);

    // Load lyrics
    _loadLyrics();

    // Handling remote:// paths: resolves to streaming URL
    String playPath = _currentPath;
    if (_currentPath.startsWith('remote://')) {
      // When it is opened for the first time, the caller (FileManagerProvider) has already established a stream for the current song, and the address is at
      // widget.audioPath inside. At this time, if you press remote:// to parse again, the stream will be created repeatedly, and the caller will
      // The created session will never be stopped - it means that every time a song is opened, one more background download is running.
      // Therefore, the caller's stream is directly reused for the first time; only the cut song (or the caller does not provide a stream) is created here.
      final canReuseInitialStream = !_firstTrackOpened &&
          widget.audioPath.isNotEmpty &&
          !widget.audioPath.startsWith('remote://');
      if (canReuseInitialStream) {
        playPath = widget.audioPath;
        // Make a note of it. Dispose / When switching songs, you can stop the session created by the caller and handed over to this page to take over.
        _currentStreamUrl = playPath;
      } else {
        // Clean up the last remote streaming session
        await _stopCurrentStream();
        final resolved = await _resolveRemotePath(_currentPath);
        if (resolved == null) {
          debugPrint('Remote path resolution failed: $_currentPath');
          return;
        }
        playPath = resolved;
        _currentStreamUrl = playPath;
      }
    }
    _firstTrackOpened = true;

    // For remote files that are being cached, wait until the download completes
    // (download goes to .partial file, then renames to the actual file)
    if (widget.isRemote && !playPath.startsWith('http') && !_currentPath.startsWith('remote://')) {
      final file = File(playPath);
      final initialSize = file.existsSync() ? file.lengthSync() : 0;
      if (initialSize < 1024) { // less than 1KB = placeholder file
        setState(() => _isWaitingForCache = true);
        _cacheCheckTimer = Timer.periodic(const Duration(milliseconds: 500), (timer) async {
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
                // The equalizer is hooked before open (consistent with the video player, af takes effect with the audio chain initialization)
                _initEqualizer();
                await _openMediaSafe(Media(playPath), play: play);
                player.setRate(_playbackSpeed);
                player.setPitch(_pitch);
                _resetFade();
                _loadLyrics();
                _initEqualizer();
              }
            }
          } catch (_) {}
        });
        return;
      }
    }
    // The equalizer is hooked before open: consistent with the video player, mpv applies the af filter when it initializes the audio chain,
    // Avoid the problem that dynamically modifying af during playback does not take effect on Android.
    _initEqualizer();
    if (!await _openMediaSafe(Media(playPath), play: play)) return;
    player.setRate(_playbackSpeed);
    player.setPitch(_pitch);
    _resetFade();
    // Apply the preset again after the audio is opened successfully (overriding the edge case where af is reset after open)
    _initEqualizer();
  }

  /// Stop the current remote streaming session
  Future<void> _stopCurrentStream() async {
    if (_currentStreamUrl != null) {
      await RemoteStreamingService.instance.stopStreaming(_currentStreamUrl!);
      _currentStreamUrl = null;
    }
  }

  /// Open the audio file; if the underlying file access fails (typically the "all file management"
  /// permission is in the ghost authorization state after clearing the data, and the media_kit open
  /// fails directly), the uncaught exception will no longer cause the application to crash.
  /// Instead, a boot dialog box will pop up, asking the user to go to the settings to "turn off and
  /// re-open all file management permissions" and try again. Returning true indicates that playback
  /// has been initiated successfully, false indicates failure and the user has been guided to
  /// re-authorize.
  Future<bool> _openMediaSafe(Media media, {bool play = true}) async {
    try {
      await player.open(media, play: play);
      return true;
    } catch (e) {
      debugPrint('[Z3nF113] audio open failed (likely storage permission): $e');
      if (mounted) _showStoragePermissionDialog();
      return false;
    }
  }

  /// Guidance when audio access fails: Prompt to re-grant the "All File Management" permission
  /// (consistent with the behavior of manually "turning off and on" the permission after clearing
  /// the data to restore it) to avoid direct crash.
  void _showStoragePermissionDialog() {
    if (!mounted) return;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(L10n.of(context).msg_grant_full_storage_permission),
        content: const Text(
          'Cannot access this audio file. The "All files access" permission may not be fully active.\n'
          'Please turn the permission off and on again in system settings, then retry.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(L10n.of(context).ui_cancel),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              const channel = MethodChannel('com.n1g31.z3nf113/permissions');
              channel
                  .invokeMethod('openManageExternalStorageSettings')
                  .catchError((_) => openAppSettings());
            },
            child: Text(L10n.of(context).ui_open_settings),
          ),
        ],
      ),
    );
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
        // WebDAV streaming: keep connected (cleaned by GC)
        return streamUrl;
      }

      // Non-HTTP streaming protocols (FTP/SFTP, etc.): via local proxy server
      // Independent connections for on-demand random reads (drag progress bar), separate sessions from background sequential downloads
      final seekClient = FileManagerProvider.createRemoteClient(conn);
      try {
        await seekClient.connect();
        // Get file size to support seekable streaming (required for progress bar/drag progress bar).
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

  void _resetFade() {
    _fadeController.forward(from: 0);
  }

  void _selectTrack(int index) {
    if (index == _currentIndex) return;
    _currentIndex = index;
    setState(() {
      position = Duration.zero;
      duration = Duration.zero;
    });
    _openTrack();
    // Aligned with _playNext/_playPrevious: The notification bar and the queue subscript of the handler must be synchronized in the background session.
    // Otherwise, after requesting a song from the queue panel, the notification bar will still display the previous song, and switching songs in the background will also start from the old position.
    if (_isBackgroundMode) _updateBackgroundItem();
  }

  void _playNext() {
    if (_allSongs.isEmpty) return;
    if (_isShuffled) {
      _shufflePos = (_shufflePos + 1) % _shuffleQueue.length;
      _currentIndex = _shuffleQueue[_shufflePos];
    } else {
      _currentIndex = (_currentIndex + 1) % _allSongs.length;
    }
    setState(() {
      position = Duration.zero;
      duration = Duration.zero;
    });
    _openTrack();
    if (_isBackgroundMode) _updateBackgroundItem();
  }

  void _playPrevious() {
    if (_allSongs.isEmpty) return;
    if (_isShuffled) {
      _shufflePos = (_shufflePos - 1 + _shuffleQueue.length) % _shuffleQueue.length;
      _currentIndex = _shuffleQueue[_shufflePos];
    } else {
      _currentIndex = (_currentIndex - 1 + _allSongs.length) % _allSongs.length;
    }
    setState(() {
      position = Duration.zero;
      duration = Duration.zero;
    });
    _openTrack();
    if (_isBackgroundMode) _updateBackgroundItem();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // This page will be destroyed and the player will no longer be held ⇒ Cancellation of registration (**with player identity**). Notification bar later
    // You can safely retire it by "turning it off" or binding it to another player; if it is still registered, the player will be treated as
    // "Someone holds it" and never recycles it (leaks an mpv instance + decoding thread).
    getAudioHandler().clearForegroundHolds(player);
    // Save current playback progress
    if (position.inMilliseconds > 0) {
      PreferencesService.savePlaybackPosition(_currentPath, position.inMilliseconds);
    }
    _positionSaveTimer?.cancel();
    _cacheCheckTimer?.cancel();
    _sleepTimer?.cancel();
    _immersiveChromeTimer?.cancel();
    _fadeController.dispose();
    // Clear desktop lyrics floating window
    _desktopLyricClickSub?.cancel();
    _desktopLyricClickSub = null;
    // ⚠️ Remove the event subscription hanging on the player: the player will be retained in background play mode (the music continues
    // (player), if not removed, more and more will be piled up on the reused player (see the _playerSubs declaration).
    _cancelPlayerSubs();
    // Clean up remote streaming session
    _stopCurrentStream();
    if (_isBackgroundMode) {
      // Let audio keep playing in background — don't dispose player
      // Desktop lyrics should also remain displayed and not disappear when the page is closed.
      // DesktopLyricController continues to run, updating lyrics independently of the widget lifecycle
      getAudioHandler().setSkipCallback(null);
      // Background mode: keep the equalizer (player is still playing in the background), do not detach,
      // Otherwise, af will be cleared after switching to the background, and the default will become invalid and return to Flat.
    } else {
      // Non-background mode: Stop the controller and hide the floating window
      DesktopLyricController.instance.stop();
      DesktopLyricService.instance.hide();
      // Clear the skip callback at the same time: the background session has ended, and the remaining callbacks will point to the destroyed State.
      // This will cause the handler's completed monitoring to be misjudged as "page takeover" and not automatically switch songs.
      getAudioHandler().setSkipCallback(null);
      // ⚠️ Unbind the equalizer first and wait for it to complete before destroying the player (see _disposePlayerAfterEqDetach).
      _disposePlayerAfterEqDetach();
      getAudioHandler().detach();
    }
    super.dispose();
  }

  // ─── Shuffle helpers ────────────────────────────────────────────────────

  void _buildShuffleQueue() {
    _shuffleQueue = List.generate(_allSongs.length, (i) => i);
    _shuffleQueue.shuffle();
    // Move current song to front so it plays now, rest is shuffled
    _shuffleQueue.remove(_currentIndex);
    _shuffleQueue.insert(0, _currentIndex);
    _shufflePos = 0;
  }

  /// Map unified playback mode to _repeatMode / _isShuffled
  void _applyPlaybackMode(int mode) {
    switch (mode) {
      case 0: // List play
        _repeatMode = 0;
        _isShuffled = false;
        break;
      case 1: // List loop
        _repeatMode = 2;
        _isShuffled = false;
        break;
      case 2: // single loop
        _repeatMode = 1;
        _isShuffled = false;
        break;
      case 3: // shuffle
        _repeatMode = 0;
        _isShuffled = true;
        _buildShuffleQueue();
        break;
    }
  }

  /// Select the play mode from the dialog menu (0=list play 1=list loop 2=single loop 3=random).
  void _selectPlaybackMode(int mode) {
    if (mode == _playbackMode) return;
    final l10n = L10n.of(context);
    setState(() {
      _playbackMode = mode;
      _applyPlaybackMode(_playbackMode);
    });
    PreferencesService.saveAudioPlaybackMode(_playbackMode);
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
  }

  void _showQueueSheet(Color accentColor) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      // The inner DraggableScrollableSheet is already responsible for dragging; the outer modal drag will be combined with the queue list
      // Scroll grabs the gesture, and the panel may be closed directly when it is pulled down to the top.
      enableDrag: false,
      backgroundColor: Colors.transparent,
      builder: (context) => DraggableScrollableSheet(
        initialChildSize: 0.65,
        maxChildSize: 0.9,
        minChildSize: 0.4,
        builder: (_, controller) => AudioQueueSheet(
          songs: _allSongs,
          currentIndex: _currentIndex,
          onSelectSong: _selectTrack,
          accentColor: accentColor,
          scrollController: controller,
        ),
      ),
    );
  }

  /// Detect whether the lyrics are just placeholder text (such as the "No Lyrics/Music Only" prompt
  /// returned by a third-party lyrics source). If so, treat it as having no lyrics and let the UI
  /// display multilingual prompts.
  List<LyricLine>? _sanitizeLyrics(List<LyricLine>? lyrics) {
    if (lyrics == null || lyrics.isEmpty) return lyrics;
    // Only for single line placeholder text
    if (lyrics.length > 1) return lyrics;
    final text = lyrics.first.text.trim();
    const placeholderSubstrings = {
      '\u6b64\u6b4c\u66f2\u4e3a\u6ca1\u6709\u586b\u8bcd\u7684\u7eaf\u97f3\u4e50',
      '\u6b64\u6b4c\u66f2\u70ba\u6c92\u6709\u586b\u8a5e\u7684\u7d14\u97f3\u6a02',
      '\u8bf7\u60a8\u6b23\u8d4f',
      '\u8acb\u60a8\u6b23\u8cde',
      '\u6ca1\u6709\u586b\u8bcd',
      '\u6c92\u6709\u586b\u8a5e',
      '\u7eaf\u97f3\u4e50',
      '\u7d14\u97f3\u6a02',
      'This track has no lyrics',
      'No lyrics',
    };
    final lower = text.toLowerCase();
    for (final p in placeholderSubstrings) {
      if (lower.contains(p.toLowerCase())) {
        _lyricsWerePlaceholder = true;
        return null;
      }
    }
    return lyrics;
  }

  /// Playback position for lyrics: the position after overall offset.
  ///
  /// The offset is the "overall translation amount of the lyrics timeline": subtract the offset
  /// from the playback position and give it to the lyrics view. A positive value makes the lyrics
  /// appear later (the lyrics are slower), and a negative value makes the lyrics appear earlier
  /// (the lyrics are faster). `findCurrentLineIndex` / `graphemeFillAt` are safe for negative
  /// values (no current row).
  Duration get _lyricPosition =>
      Duration(milliseconds: position.inMilliseconds - _lyricOffsetMs);

  /// Refresh the lyrics offset that takes effect: single coverage takes priority, otherwise global;
  /// synchronize to desktop lyrics.
  void _refreshLyricOffset() {
    final ms = PreferencesService.getLyricOffsetForSong(_currentPath) ??
        PreferencesService.getLyricOffsetGlobal();
    DesktopLyricController.instance.setOffsetMs(ms);
    if (!mounted) return;
    if (ms != _lyricOffsetMs) {
      setState(() => _lyricOffsetMs = ms);
    }
  }

  /// Remote audio embedded lyrics: Press remote://{connectionId}|{path} to parse out the
  /// connection, get the file header 2MB to a temporary file through [RemoteClient.downloadRange],
  /// and then use [EmbeddedLyricsService] to parse. If it fails, it returns null silently and does
  /// not affect subsequent online searches.
  Future<List<LyricLine>?> _extractRemoteEmbeddedLyrics(String remotePath) async {
    File? tmp;
    try {
      final uriPart = remotePath.substring('remote://'.length);
      final separatorIndex = uriPart.indexOf('|');
      if (separatorIndex < 0) return null;
      final connectionId = uriPart.substring(0, separatorIndex);
      final remoteFilePath = uriPart.substring(separatorIndex + 1);

      final conn = NetworkConnectionsService.getConnections().where((c) => c.id == connectionId).firstOrNull;
      if (conn == null) return null;

      final client = FileManagerProvider.createRemoteClient(conn);
      await client.connect();
      final tempDir = await getTemporaryDirectory();
      tmp = File(p.join(tempDir.path, 'z3nf113_embedded_lyrics_head'));
      try {
        await client.downloadRange(remoteFilePath, tmp.path, 0, 2 * 1024 * 1024);
      } finally {
        try {
          await client.disconnect();
        } catch (_) {}
      }

      final snapshot = tmp;
      return await Isolate.run(() => EmbeddedLyricsService.extractSync(snapshot.path));
    } catch (_) {
      return null;
    } finally {
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  /// Automatically load the lyrics of the current song
  void _loadLyrics() {
    final audioPath = _currentPath;
    final generation = ++_lyricsLoadGeneration;
    final title = _currentTitle;
    final artist = _getDisplayArtist();
    // Song title/artist for online search (use if artist metadata is available, otherwise split by file name).
    // Calculate it before asynchronously: context (L10n) is used in it, and it is unsafe to retrieve it after crossing await.
    final searchMeta = _lyricSearchMeta();

    // Switch songs: Recalculate the overall offset of lyrics based on the new song (single coverage/global).
    _refreshLyricOffset();

    setState(() {
      _lyrics = null;
      _isLoadingLyrics = true;
      _lyricsWerePlaceholder = false;
      _lyricDiag = null;
    });

    // Loading lyrics asynchronously
    Future(() async {
      // 1. Try to load locally first
      final loaded = LyricParser.loadLyricForAudio(audioPath);

      // Only the latest loaded result is applied to avoid overwriting due to competition between songs.
      if (generation != _lyricsLoadGeneration) return;

      if (loaded != null) {
        final sanitized = _sanitizeLyrics(loaded.lyrics);
        if (mounted) {
          setState(() {
            _lyrics = sanitized;
            _isLoadingLyrics = false;
          });
          if (_desktopLyricEnabled) {
            DesktopLyricController.instance.setLyrics(sanitized);
          }
        }
        return;
      }

      // 1.5 Local.lrc not found: Trying to embed lyrics in the audio file. Local files directly read the tag area;
      // remote:// virtual path via RemoteClient.downloadRange to get the file header
      // (The lyrics tag area of FLAC/OGG/ID3/M4A-faststart is all in the file header) and then parsed;
      // Pure http streaming address cannot be read randomly by bytes and skipped.
      final isHttpStream = audioPath.startsWith('http');
      final isRemoteVirtual = audioPath.startsWith('remote://');
      if (!isHttpStream) {
        List<LyricLine>? embedded;
        String diag = '';
        try {
          if (isRemoteVirtual) {
            embedded = await _extractRemoteEmbeddedLyrics(audioPath);
          } else {
            embedded = await Isolate.run(
              () => EmbeddedLyricsService.extractSync(audioPath),
            );
            if (embedded == null || embedded.isEmpty) {
              // If parsing in the isolate fails due to dependency graph/platform channel differences, the main isolate will directly retry.
              diag = 'isolate miss';
              debugPrint('[EmbeddedLyrics] isolate miss, main thread retry: $audioPath');
              embedded = EmbeddedLyricsService.extractSync(audioPath);
            }
          }
        } catch (e) {
          diag = 'Error: $e';
          debugPrint('[EmbeddedLyrics] Extraction exception: $e ($audioPath)');
          if (!isRemoteVirtual) {
            try {
              embedded = EmbeddedLyricsService.extractSync(audioPath);
            } catch (_) {}
          }
        }
        debugPrint('[EmbeddedLyrics] path=$audioPath lines=${embedded?.length} $diag');
        if (generation != _lyricsLoadGeneration) return;

        if (embedded != null && embedded.isNotEmpty) {
          final sanitized = _sanitizeLyrics(embedded);
          if (mounted) {
            setState(() {
              _isLoadingLyrics = false;
              if (sanitized != null) _lyrics = sanitized;
            });
            if (sanitized != null && _desktopLyricEnabled) {
              DesktopLyricController.instance.setLyrics(sanitized);
            }
          }
          // Embedded lyrics are considered "words": even if they are judged as pure music placeholder text,
          // There is no longer an online search, and the behavior is consistent with local.lrc hits.
          if (sanitized != null) return;
          if (_lyricsWerePlaceholder) return;
        } else if (mounted && !isRemoteVirtual) {
          // When there is a miss, the reason is displayed below the lyrics card to facilitate direct location of the real machine.
          final reason = EmbeddedLyricsService.diagnoseSync(audioPath);
          if (generation == _lyricsLoadGeneration) {
            setState(() => _lyricDiag = 'Embedded lyrics: $diag $reason');
          }
        }
      }

      // 2. Lyrics not found locally: Search online when the "Automatically download lyrics" switch is turned on (word-by-word priority).
      // Each song can only be tried once per session; turning off the switch will keep the song without lyrics (the user can still search manually).
      // If the artist is missing when entering, the label fallback may have been parsed at this time - make up for the real one
      // Artist (no need to recalculate _lyricSearchMeta: it uses context internally and is unsafe across await).
      var effectiveMeta = searchMeta;
      if (searchMeta.artist.isEmpty) {
        final cachedArtist = _artistTagCache[audioPath];
        if (cachedArtist != null && cachedArtist.isNotEmpty) {
          effectiveMeta = (title: searchMeta.title, artist: cachedArtist);
        }
      }
      final canAutoDownload =
          PreferencesService.getAutoDownloadLyrics() &&
          audioPath.startsWith('/') &&
          effectiveMeta.title.isNotEmpty &&
          _autoLyricTried.add(audioPath);

      if (canAutoDownload) {
        debugPrint(
          '[LyricSearch] No local lyrics, automatic online search: ${effectiveMeta.title} - ${effectiveMeta.artist}',
        );
        final auto = await LyricSearchService.searchAndDownload(
          title: effectiveMeta.title,
          artist: effectiveMeta.artist,
          audioPath: audioPath,
        );
        if (auto != null && mounted && generation == _lyricsLoadGeneration) {
          final sanitized = _sanitizeLyrics(auto.lyrics);
          setState(() {
            _lyrics = sanitized;
            _isLoadingLyrics = false;
          });
          if (_desktopLyricEnabled) {
            DesktopLyricController.instance.setLyrics(sanitized);
          }
          _showAutoLyricToast();
          return;
        }
      } else {
        debugPrint('[LyricSearch] Lyrics not found locally, skip automatic online search: $title - $artist');
      }

      if (mounted && generation == _lyricsLoadGeneration) {
        setState(() {
          _lyrics = null;
          _isLoadingLyrics = false;
        });
        if (_desktopLyricEnabled) {
          DesktopLyricController.instance.setLyrics(null);
        }
      }
    });
  }

  /// Give a light reminder when lyrics are automatically downloaded, otherwise the user will not
  /// know where the lyrics come from.
  void _showAutoLyricToast() {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          L10n.of(context).ui_lyrics_auto_downloaded,
          style: const TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.w600,
          ),
        ),
        backgroundColor: Colors.deepPurpleAccent,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
  }

  /// Manually select lyrics files
  Future<void> _selectLyricFile() async {
    try {
      final fileManager = context.read<FileManagerProvider>();
      final rootPath = fileManager.rootPath;
      final pickedPaths = await InternalFilePickerScreen.show(
        context,
        rootPath: rootPath,
      );
      if (pickedPaths == null || pickedPaths.isEmpty) return;

      final lrcPath = pickedPaths.first;
      final lyrics = LyricParser.loadFromFile(lrcPath);
      if (lyrics != null && mounted) {
        // Save the mapping relationship so that it can be automatically loaded when switching songs and switching back again.
        await PreferencesService.saveLyricMapping(_currentPath, lrcPath);
        setState(() {
          _lyrics = lyrics;
          _lyricsDisplayMode = 2;
        });
        // The user manually specified the lyrics file: switch to half-screen display and remember this mode.
        PreferencesService.saveLyricsDisplayMode(2);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).ui_lyrics_loaded, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
            backgroundColor: Colors.deepPurpleAccent,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
        );
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).ui_lyrics_load_failed, style: const TextStyle(color: Colors.white)),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
        );
      }
    } catch (e) {
      debugPrint('[Z3nF113] Failed to select lyrics file: $e');
    }
  }

  /// The delimiter used for segmentation in naming such as "song title + separator + artist"
  /// (arranged by priority).
  ///
  /// Dashes with spaces come first ("song title - singer" is the most common way to write it),
  /// followed by various dash variations, and finally underscores/vertical bars - user agreement:
  /// **As long as a symbol appears after the song title, the following will be regarded as the
  /// singer's name**. The last occurrence of each delimiter is taken ("Song Title - Artist - Album"
  /// is also correct).
  static const List<String> _kTitleArtistSeparators = <String>[
    ' - ',
    ' – ',
    ' — ',
    ' -',
    '- ',
    '-',
    '–',
    '—',
    '−',
    '－',
    '‐',
    '_',
    '\u4e28',
    '｜',
    '|',
  ];

  /// Sound quality/format tag: When it appears after the separator, it is **not** the singer's name
  /// ("Song Title_320k" or the like). If it is hit, it will not be segmented to avoid filling in
  /// the search box with "320k" as the singer.
  static const Set<String> _kNotArtistTokens = <String>{
    'mp3',
    'flac',
    'wav',
    'ape',
    'aac',
    'm4a',
    'ogg',
    'opus',
    'wma',
    'dsd',
    '320k',
    '192k',
    '128k',
    '256k',
    'hq',
    'sq',
    '\u65e0\u635f',
    '\u6807\u51c6',
    '\u9ad8\u54c1\u8d28',
    'lossless',
    'standard',
    'high quality',
  };

  /// Intelligently separates the song name and artist name from the full file name (or title),
  /// returning null to indicate that the separation cannot be performed.
  List<String>? _trySplitTitleAndArtist(String raw) {
    if (raw.isEmpty) return null;
    for (final sep in _kTitleArtistSeparators) {
      final idx = raw.lastIndexOf(sep);
      if (idx <= 0 || idx >= raw.length - sep.length) continue;
      final title = raw.substring(0, idx).trim();
      final artist = raw.substring(idx + sep.length).trim();
      // Remove common suffixes/tags from file names
      final cleanArtist = artist
          .replaceAll(RegExp(r'\s*[（(][^)）]*[)）]\s*$'), '')
          .replaceAll(RegExp(r'\s*\[[^\]]*\]\s*$'), '')
          .trim();
      if (title.isEmpty || cleanArtist.length <= 1) continue;
      // Pure numbers (the track number of "Song Title_01") and sound quality labels are not singers.
      if (RegExp(r'^\d+$').hasMatch(cleanArtist)) continue;
      if (_kNotArtistTokens.contains(cleanArtist.toLowerCase())) continue;
      return [title, cleanArtist];
    }
    return null;
  }

  /// The file name of the local audio (without extension); remote path (not starting with '/')
  /// returns null.
  String? get _localBaseName {
    final path = _currentPath;
    if (!path.startsWith('/')) return null;
    return p.basenameWithoutExtension(path);
  }

  /// "Song title/artist" for online lyrics search.
  ///
  /// rule:
  /// · The audio comes with artist information ⇒ Use it for the singer box (no need to fill in placeholder copy such as "Unknown Artist");
  /// · No artist information ⇒ Leave the artist box **blank** and use the artist extracted from the file name instead
  /// ("Song Title - Singer" / "Song Title - Singer"); if it cannot be removed, leave it blank and let the user fill it in;
  /// · When there is a separator in the title, only the first half of the **song title box** will be left (otherwise the entire string of "song title-singer" will be
  /// If I search for it as a song title, I can’t find it basically.)
  ({String title, String artist}) _lyricSearchMeta() {
    var rawArtist = _currentArtist.trim();
    // When entering from the category page, artist may have been replaced with interface placeholder copy, which is also recognized as "None" here.
    final unknownLabel = L10n.of(context).msg5e32276d;
    // When the MediaStore is missing an artist, if the label fallback has parsed out the real artist, it will be used first.
    // Online lyrics searches have a higher hit rate.
    if (FileUtils.isUnknownArtist(rawArtist) || rawArtist == unknownLabel) {
      final fallback = _tagArtistFallback;
      if (fallback != null) rawArtist = fallback;
    }
    final artistKnown =
        !FileUtils.isUnknownArtist(rawArtist) && rawArtist != unknownLabel;

    var title = _currentTitle.trim();
    // MediaStore titles occasionally have extensions, remove them and then participate in splitting.
    title = title
        .replaceAll(
          RegExp(
            r'\.(mp3|flac|wav|m4a|aac|ogg|opus|ape|wma)$',
            caseSensitive: false,
          ),
          '',
        )
        .trim();

    final fromTitle = _trySplitTitleAndArtist(title);
    final base = _localBaseName;
    final fromName = base == null ? null : _trySplitTitleAndArtist(base);

    return (
      title: fromTitle != null ? fromTitle[0] : title,
      artist: artistKnown ? rawArtist : (fromTitle?[1] ?? fromName?[1] ?? ''),
    );
  }

  /// An online lyrics search dialog box pops up: search first, list candidate results, and manually
  /// select by the user to avoid automatic matching errors when there are different singers with
  /// the same name.
  Future<void> _showLyricSearchDialog() async {
    // The song title/singer is determined by [_lyricSearchMeta]: if there is artist metadata, use it.
    // If not, it will be split according to the file name "Song Title-Singer"; if there is neither, the singer box will be left blank (no placeholder copy will be filled in).
    final meta = _lyricSearchMeta();
    final songTitle = meta.title;
    final artistForSearch = meta.artist;

    final titleController = TextEditingController(text: songTitle);
    final artistController = TextEditingController(text: artistForSearch);

    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    String? errorMessage;
    bool isSearching = false;
    List<LyricSearchResult> results = [];
    var view = 'form'; // form | results | notFound

    // Current search source (compact selection line at the top of the dialog; cutting the source means writing to the disk and automatically re-searching the current keywords).
    var currentSource = lyricSearchSourceFromName(
      PreferencesService.getLyricSearchSource(),
    );

    // Source display name (same set of ui_lyric_source_* copywriting as the lyrics settings page).
    String sourceLabel(L10n l10n, LyricSearchSource s) {
      switch (s) {
        case LyricSearchSource.auto:
          return l10n.ui_lyric_source_auto;
        case LyricSearchSource.qq:
          return l10n.ui_lyric_source_qq;
        case LyricSearchSource.kugou:
          return l10n.ui_lyric_source_kugou;
        case LyricSearchSource.lrclib:
          return l10n.ui_lyric_source_lrclib;
      }
    }

    // The source id of the search results → source option (the result logo is used as the display name).
    LyricSearchSource sourceOf(LyricSourceId id) {
      switch (id) {
        case LyricSourceId.qq:
          return LyricSearchSource.qq;
        case LyricSourceId.kugou:
          return LyricSearchSource.kugou;
        case LyricSourceId.lrclib:
          return LyricSearchSource.lrclib;
      }
    }

    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          // Perform a search and list candidate results
          Future<void> doSearch() async {
            final title = titleController.text.trim();
            final artist = artistController.text.trim();
            if (title.isEmpty) {
              setDialogState(() => errorMessage = l10n.ui_lyrics_not_found_online);
              return;
            }
            setDialogState(() {
              isSearching = true;
              errorMessage = null;
            });
            // Multi-source aggregation search: auto=three sources concurrently, the results are merged into a list; specified source=only search this source
            final multi = await LyricSearchService.searchAll(
              title: title,
              artist: artist,
            );
            if (!ctx.mounted) return;
            setDialogState(() {
              isSearching = false;
              if (multi.results.isEmpty) {
                // All the sources requested this time have failed (auto=all three sources concurrently are empty)
                view = 'notFound';
              } else {
                results = multi.results;
                view = 'results';
              }
            });
          }

          // Source selection row at the top of the dialog: a row of compact chips (Auto/QQ Music/Kugou/LRCLIB),
          // Doesn't take up a lot of cards. After cutting the source: Result/View not found, directly use the current keywords to automatically re-search
          // (Experience closed loop), the form view does not interrupt input (effective when clicking "Online Search").
          Widget buildSourceSelector() {
            return SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final s in LyricSearchSource.values)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(sourceLabel(l10n, s)),
                        selected: s == currentSource,
                        visualDensity: VisualDensity.compact,
                        labelPadding: const EdgeInsets.symmetric(horizontal: 8),
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        onSelected: (sel) {
                          if (!sel || s == currentSource) return;
                          PreferencesService.saveLyricSearchSource(s.name);
                          setDialogState(() => currentSource = s);
                          if (view != 'form') doSearch();
                        },
                      ),
                    ),
                ],
              ),
            );
          }

          // The user manually selects a song and then downloads it
          Future<void> pickSong(LyricSearchResult song) async {
            setDialogState(() => isSearching = true);
            final download = await LyricSearchService.downloadForSong(
              song: song,
              audioPath: _currentPath,
            );
            if (!ctx.mounted) return;
            if (download != null) {
              Navigator.pop(ctx, true);
            } else {
              setDialogState(() {
                isSearching = false;
                errorMessage = l10n.ui_lyrics_not_found_online;
              });
            }
          }

          // Main content
          Widget body;
          if (view == 'results') {
            body = SizedBox(
              width: 320,
              height: 380,
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: results.length,
                separatorBuilder: (_, __) => Divider(color: Colors.white12, height: 1),
                itemBuilder: (_, i) {
                  final song = results[i];
                  final subParts = <String>[
                    if (song.singer.isNotEmpty) song.singer,
                    if (song.albumName != null && song.albumName!.isNotEmpty) song.albumName!,
                  ];
                  return ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                    title: Row(
                      children: [
                        Flexible(
                          child: Text(
                            song.title,
                            style: TextStyle(
                              color: isDark ? Colors.white : theme.colorScheme.onSurface,
                              fontSize: 15,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 6),
                        // "Word by word/sentence by sentence" logo: marks the form of lyrics expected to be downloaded for this entry
                        // (After downloading, the player will still automatically recognize and enhance according to the content).
                        _LyricTypeTag(
                          label: song.enhanced
                              ? l10n.ui_lyric_enhanced_tag
                              : l10n.ui_lyric_plain_tag,
                          enhanced: song.enhanced,
                        ),
                        const SizedBox(width: 4),
                        // Source logo: The auto mode three source results are combined and displayed, marking which source the entry comes from.
                        // (Reuse the ui_lyric_source_* copy of the lyrics settings page).
                        _LyricSourceTag(
                          label: sourceLabel(l10n, sourceOf(song.source)),
                        ),
                      ],
                    ),
                    subtitle: subParts.isNotEmpty
                        ? Text(
                            subParts.join(' · '),
                            style: TextStyle(color: Colors.white54, fontSize: 12),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          )
                        : null,
                    trailing: isSearching
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.chevron_right, color: Colors.white38),
                    onTap: isSearching ? null : () => pickSong(song),
                  );
                },
              ),
            );
          } else if (view == 'notFound') {
            body = SizedBox(
              width: 300,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 16),
                  Icon(Icons.search_off_rounded, color: Colors.orange.shade400, size: 40),
                  const SizedBox(height: 12),
                  Text(
                    // All the sources requested this time have failed (auto=all three sources concurrently are empty): Prompt that all sources have been tried.
                    l10n.ui_lyric_no_result_all_sources,
                    style: TextStyle(
                      color: isDark ? Colors.white70 : theme.colorScheme.onSurface.withValues(alpha: 0.6),
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    l10n.ui_lyrics_not_found_online,
                    style: TextStyle(
                      color: isDark ? Colors.white54 : theme.colorScheme.onSurface.withValues(alpha: 0.45),
                      fontSize: 12,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            );
          } else {
            body = SizedBox(
              width: 300,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: titleController,
                    enabled: !isSearching,
                    style: TextStyle(color: isDark ? Colors.white : theme.colorScheme.onSurface),
                    decoration: InputDecoration(
                      labelText: l10n.ui_lyric_search_song_title,
                      labelStyle: TextStyle(color: theme.colorScheme.primary.withValues(alpha: 0.7)),
                      filled: true,
                      fillColor: isDark ? Colors.white.withValues(alpha: 0.05) : theme.colorScheme.onSurface.withValues(alpha: 0.04),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(16),
                        borderSide: BorderSide.none,
                      ),
                      prefixIcon: Icon(Icons.music_note_rounded, color: theme.colorScheme.primary.withValues(alpha: 0.6), size: 20),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: artistController,
                    enabled: !isSearching,
                    style: TextStyle(color: isDark ? Colors.white : theme.colorScheme.onSurface),
                    decoration: InputDecoration(
                      labelText: l10n.ui_lyric_search_artist,
                      labelStyle: TextStyle(color: theme.colorScheme.primary.withValues(alpha: 0.7)),
                      filled: true,
                      fillColor: isDark ? Colors.white.withValues(alpha: 0.05) : theme.colorScheme.onSurface.withValues(alpha: 0.04),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(16),
                        borderSide: BorderSide.none,
                      ),
                      prefixIcon: Icon(Icons.person_rounded, color: theme.colorScheme.primary.withValues(alpha: 0.6), size: 20),
                    ),
                  ),
                  if (isSearching) ...[
                    const SizedBox(height: 20),
                    const Center(child: CircularProgressIndicator()),
                    const SizedBox(height: 8),
                    Text(
                      l10n.ui_lyrics_searching,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: isDark ? Colors.white70 : theme.colorScheme.onSurface.withValues(alpha: 0.5),
                        fontSize: 13,
                      ),
                    ),
                  ],
                  if (errorMessage != null && !isSearching) ...[
                    const SizedBox(height: 16),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                      decoration: BoxDecoration(
                        color: Colors.orangeAccent.shade100.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: Colors.orangeAccent.shade100.withValues(alpha: 0.3)),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.info_outline_rounded, color: Colors.orange.shade600, size: 18),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              errorMessage!,
                              style: TextStyle(
                                color: isDark ? Colors.orange.shade200 : Colors.orange.shade800,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            );
          }

          // Action button
          List<Widget> actions;
          if (view == 'results' || view == 'notFound') {
            actions = [
              TextButton(
                onPressed: isSearching
                    ? null
                    : () => setDialogState(() {
                          view = 'form';
                          results = [];
                          errorMessage = null;
                        }),
                child: Text(l10n.ui_back, style: TextStyle(color: isDark ? Colors.white70 : theme.colorScheme.onSurface.withValues(alpha: 0.6))),
              ),
            ];
          } else {
            actions = [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(l10n.ui_cancel, style: TextStyle(color: isDark ? Colors.white70 : theme.colorScheme.onSurface.withValues(alpha: 0.6))),
              ),
              TextButton(
                onPressed: isSearching ? null : doSearch,
                child: Text(l10n.ui_search_lyrics_online, style: TextStyle(color: theme.colorScheme.primary, fontWeight: FontWeight.bold)),
              ),
            ];
          }

          return AlertDialog(
            backgroundColor: isDark ? const Color(0xFF1E1E2E) : theme.colorScheme.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
            title: Row(
              children: [
                Icon(Broken.music_filter, color: theme.colorScheme.primary, size: 22),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    l10n.ui_search_lyrics_online,
                    style: TextStyle(
                      color: isDark ? Colors.white : theme.colorScheme.onSurface,
                      fontWeight: FontWeight.bold,
                      fontSize: 18,
                    ),
                  ),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Top source selection row: compact chips, switch to write disk and automatically re-search in the results view
                buildSourceSelector(),
                const SizedBox(height: 12),
                body,
              ],
            ),
            actions: actions,
          );
        },
      ),
    );

    // Clean up the controller
    titleController.dispose();
    artistController.dispose();

    if (!mounted || result != true) return;

    // If the dialog box returns true, it means the download is successful, reload lyrics
    _loadLyrics();
  }

  /// Lyrics display mode menu (pops up after clicking the lyrics button): The first group is the
  /// display mode (off/single line/half screen/full screen), and the animation style is under the
  /// divider. The dialog will be closed when the display mode is selected; the animation style is
  /// changed to a drop-down box, and after selection, the dialog can be continuously compared.
  void _showLyricModeMenu() {
    final l10n = L10n.of(context);
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      // When the drop-down box is expanded, the maximum menu size is 380dp. Plus the 4 display mode entries above will exceed the default
      // 9/16 Screen height ⇒ Release height limit + internal scrolling (small screen/landscape screen).
      isScrollControlled: true,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        final isDark = theme.brightness == Brightness.dark;
        final surface =
            isDark ? const Color(0xFF1E1E2E) : theme.colorScheme.surface;
        final titleColor = isDark ? Colors.white : theme.colorScheme.onSurface;

        Widget item({
          required IconData icon,
          required String title,
          required bool selected,
          required VoidCallback onTap,
          String? desc,
        }) {
          return ListTile(
            leading: Icon(icon,
                color: selected
                    ? Colors.deepPurpleAccent
                    : titleColor.withValues(alpha: 0.7)),
            title: Text(title,
                style: TextStyle(
                    color: titleColor, fontWeight: FontWeight.w600)),
            subtitle: desc == null
                ? null
                : Text(desc,
                    style: TextStyle(
                        color: titleColor.withValues(alpha: 0.55),
                        fontSize: 12)),
            trailing: selected
                ? const Icon(Icons.check_circle_rounded,
                    color: Colors.deepPurpleAccent)
                : null,
            onTap: onTap,
          );
        }

        // Use StatefulBuilder to carry the partial refresh of "it takes effect when the drop-down box is selected": the dialog is maintained
        // Open and collapse to display the new style immediately and the description text to be updated simultaneously.
        Widget buildSheet(StateSetter setSheet) => SafeArea(
          child: Container(
            decoration: BoxDecoration(
              color: surface,
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(24)),
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                    child: Row(
                      children: [
                        const Icon(Broken.document,
                            color: Colors.deepPurpleAccent, size: 20),
                        const SizedBox(width: 8),
                        Text(l10n.lyric_display,
                            style: TextStyle(
                                color: titleColor,
                                fontSize: 16,
                                fontWeight: FontWeight.w700)),
                      ],
                    ),
                  ),
                  item(
                    icon: Icons.block_flipped,
                    title: l10n.lyric_mode_off,
                    selected: _lyricsDisplayMode == 0,
                    onTap: () => _setLyricDisplayMode(ctx, 0),
                  ),
                  item(
                    icon: Icons.short_text_rounded,
                    title: l10n.lyric_mode_single,
                    selected: _lyricsDisplayMode == 1,
                    onTap: () => _setLyricDisplayMode(ctx, 1),
                  ),
                  item(
                    icon: Icons.view_agenda_outlined,
                    title: l10n.lyric_mode_half,
                    selected: _lyricsDisplayMode == 2,
                    onTap: () => _setLyricDisplayMode(ctx, 2),
                  ),
                  item(
                    icon: Icons.fullscreen_rounded,
                    title: l10n.lyric_mode_full,
                    selected: _lyricsDisplayMode == 3,
                    onTap: () => _setLyricDisplayMode(ctx, 3),
                  ),
                  // ── Divider line: The top is the display mode, the bottom is the animation style ────────────
                  Container(
                    height: 1,
                    margin: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 8,
                    ),
                    color: titleColor.withValues(alpha: 0.08),
                  ),
                  // ── Animation style: drop-down box (only the currently selected style is displayed in the collapsed state) ────────
                  // The same look and feel as the "Sound Effects & Equalizer" page. 11 styles of tiles that work on any phone
                  // will overflow (the newly added 5 types are squeezed out of the screen and cannot be clicked at all), and the drop-down box is fixed
                  // It only occupies one line. It will be automatically collapsed after selection and the description text below will be synchronized.
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 6, 20, 0),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.animation_rounded,
                          color: Colors.deepPurpleAccent,
                          size: 18,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          l10n.lyric_animation_style,
                          style: TextStyle(
                            color: titleColor.withValues(alpha: 0.75),
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                    child: LyricStyleDropdown(
                      value: _lyricStyle,
                      isDark: isDark,
                      foreground: titleColor,
                      onChanged: (style) =>
                          _applyLyricStyleInline(style, setSheet),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          ),
        );

        return StatefulBuilder(
          builder: (ctx, setSheet) => buildSheet(setSheet),
        );
      },
    );
  }

  /// Applies the selected lyrics display mode (0=off / 1=single line / 2=half screen / 3=full
  /// screen). 0~2 is persistent and will be restored next time you enter the playback page; 3 is
  /// the immersive state in this page and does not drop the disk - when selected, the playback
  /// control and waveform will be closed, and after exiting immersion, it will return to the
  /// previous persistent mode.
  ///
  /// Select "Full Screen" again in the immersive state = exit immersion (the same action as "click
  /// on a blank space to bring up the UI and then select again"). There is no need to remember
  /// which mode you were in before.
  void _setLyricDisplayMode(BuildContext ctx, int mode) {
    Navigator.pop(ctx);
    if (mode == 3) {
      if (_immersive) {
        _exitImmersive();
        return;
      }
      setState(() {
        _lyricsDisplayMode = 3;
        _immersive = true;
        // When you first come in, let the UI show its face (it will automatically disappear after 2 seconds), so that the user will know that "clicking on the blank space can bring it up".
        _immersiveChromeVisible = true;
      });
      _armImmersiveChromeHideTimer();
      return;
    }
    // If you are immersed when selecting 0/1/2, exit the immersion as well (otherwise the lyrics will be hidden by the UI and the effect will not be visible).
    if (_immersive) _exitImmersive();
    setState(() => _lyricsDisplayMode = mode);
    PreferencesService.saveLyricsDisplayMode(mode);
  }

  // ─── Immersive full screen (display mode 3, valid on this page, independent routing is not promoted) ────────────────

  /// Enter the immersive state: hide the playback controls/waveforms/top bar/bottom buttons,
  /// leaving only the lyrics and background.
  void _enterImmersive() {
    if (_immersive) return;
    setState(() {
      _lyricsDisplayMode = 3;
      _immersive = true;
      _immersiveChromeVisible = true;
    });
    _armImmersiveChromeHideTimer();
  }

  /// Exit the immersive state: All UI is restored, and the display mode returns to the 0/1/2 that
  /// the user had previously persisted.
  void _exitImmersive() {
    _immersiveChromeTimer?.cancel();
    _immersiveChromeTimer = null;
    setState(() {
      _immersive = false;
      _immersiveChromeVisible = false;
      _lyricsDisplayMode = PreferencesService.getLyricsDisplayMode().clamp(
        0,
        2,
      );
    });
  }

  /// Click on a blank space in the immersive state: if it is displayed, it will be hidden
  /// immediately; if it is hidden, it will be displayed and re-timed for 2 seconds.
  void _toggleImmersiveChrome() {
    if (!_immersive) return;
    if (_immersiveChromeVisible) {
      _immersiveChromeTimer?.cancel();
      setState(() => _immersiveChromeVisible = false);
      return;
    }
    setState(() => _immersiveChromeVisible = true);
    _armImmersiveChromeHideTimer();
  }

  /// Automatically close the immersive UI after 2 seconds of no operation.
  ///
  /// - [delay] Default is 2 seconds (click on the blank space to call up the UI benchmark); press for 1 second when the user operates the control
  /// Retime, see [_noteImmersiveInteraction].
  /// - The bottom dialog/dialog box/sub-page is an independent route on top of the play page: when it is open
  /// The route of this page is not current. It will not be closed at this time. It will be rechecked every 500ms and wait until it is closed before closing.
  /// (Otherwise, when the user selects a song in the dialog, the UI will be snatched behind the scenes, and the dialog will disappear inexplicably when closed).
  void _armImmersiveChromeHideTimer([
    Duration delay = const Duration(seconds: 2),
  ]) {
    _immersiveChromeTimer?.cancel();
    _immersiveChromeTimer = Timer(delay, () {
      if (!mounted || !_immersive) return;
      if (ModalRoute.of(context)?.isCurrent == false) {
        _armImmersiveChromeHideTimer(const Duration(milliseconds: 500));
        return;
      }
      setState(() => _immersiveChromeVisible = false);
    });
  }

  /// While the immersive UI is visible, the user operates controls (previous song/next song/play
  /// pause/drag progress, etc.): Delay the automatic collapse to 1 second later.
  ///
  /// The standard for clicking on a blank space to bring up the UI is 2 seconds, but "clicking on
  /// the control" shows that the user is still using this UI - just after clicking on the previous
  /// song, the UI will be closed, and the results of switching songs cannot be seen completely, so
  /// pressing 1 second will restart the time.
  void _noteImmersiveInteraction() {
    if (!_immersive || !_immersiveChromeVisible) return;
    _armImmersiveChromeHideTimer(const Duration(seconds: 1));
  }

  /// Select the animation style from the drop-down box: **Do not close the dialog**, press "Current
  /// Display Mode" to apply - single line / half screen / full screen will take effect
  /// respectively, no longer forced to full screen. Fall back to half screen when currently off,
  /// making the selected style immediately visible.
  ///
  /// [setSheet] is only used to refresh the copy in the dialog [_lyricStyle]: the drop-down box is
  /// closed and the description text is read. The purpose of leaving a window is to allow users to
  /// continuously compare several styles (styles are visual preferences that take effect
  /// immediately), and they can be closed by clicking on a blank space.
  void _applyLyricStyleInline(LyricAnimationStyle style, StateSetter setSheet) {
    final int base = _lyricsDisplayMode == 0 ? 2 : _lyricsDisplayMode;
    setState(() {
      _lyricStyle = style;
      _lyricsDisplayMode = base;
    });
    // The dialog is an independent StatefulBuilder subtree, and the page setState cannot refresh it ⇒ required
    // Explicitly refresh once, otherwise the drop-down box will still display the old style when closed, and the description text will not be updated.
    setSheet(() {});
    PreferencesService.saveLyricAnimationStyleName(style.name);
    // Theoretically, base can only be 1/2 (full-screen routing at 3 has blocked the menu on this page); defensive clamp,
    // Avoid writing transient 3 to persistence (the read side will be clipped to 0).
    PreferencesService.saveLyricsDisplayMode(base.clamp(0, 2));
  }

  // ─── Desktop lyrics floating window ─────────────────────────────────────────────────

  /// Get the desktop lyrics color (ARGB int format, used for native layer rendering) Return
  /// [highlightColor, normalColor].
  ///
  /// ⚠️ The color matching caliber is consistent with the lyrics on the screen, **does not follow
  /// the theme color**: the sung part uses the "currently playing" color, and the unsung part uses
  /// the "unplayed" color (press to 65% opacity, retain the layering). Earlier, I took
  /// `colorScheme.primary` and changed the theme to dye the desktop lyrics into the theme color,
  /// which is completely out of touch with the color selected by the user in the lyrics settings.
  List<int> _getDesktopLyricColors() {
    final current =
        PreferencesService.getLyricColorCurrent() ?? kLyricColorCurrentDefault;
    final unplayed =
        PreferencesService.getLyricColorUnplayed() ??
        kLyricColorUnplayedDefault;
    return [current.toARGB32(), unplayed.withValues(alpha: 0.65).toARGB32()];
  }

  /// If the user opened desktop lyrics last time, restore the display (with permission
  /// verification)
  void _showDesktopLyricIfEnabled() async {
    if (!_desktopLyricEnabled) return;
    final granted = await DesktopLyricService.instance.checkPermission();
    if (!granted) {
      // Permission has been revoked, turn off the local switch
      setState(() => _desktopLyricEnabled = false);
      await PreferencesService.saveDesktopLyricEnabled(false);
      return;
    }
    if (!mounted) return;
    final colors = _getDesktopLyricColors();
    DesktopLyricController.instance.setColors(highlightColor: colors[0], normalColor: colors[1]);
    DesktopLyricController.instance.setLyrics(_lyrics);
    DesktopLyricController.instance.start(player);
  }

  /// Switch desktop lyrics floating window switch
  Future<void> _toggleDesktopLyric() async {
    if (_desktopLyricEnabled) {
      DesktopLyricController.instance.stop();
      await DesktopLyricService.instance.hide();
      setState(() => _desktopLyricEnabled = false);
      await PreferencesService.saveDesktopLyricEnabled(false);
      return;
    }
    // On: Check permissions first
    final granted = await DesktopLyricService.instance.checkPermission();
    if (!granted) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(L10n.of(context).msg_overlay_permission_required),
          duration: const Duration(seconds: 3),
        ),
      );
      // Mark waiting for permission to be granted; it will be rechecked and turned on automatically after the user returns from the system settings.
      _desktopLyricPendingPermission = true;
      await DesktopLyricService.instance.requestPermission();
      return;
    }
    await _enableDesktopLyric();
  }

  /// Actually open the desktop lyrics floating window (called when permission has been granted)
  Future<void> _enableDesktopLyric() async {
    final colors = _getDesktopLyricColors();
    DesktopLyricController.instance.setColors(highlightColor: colors[0], normalColor: colors[1]);
    DesktopLyricController.instance.setLyrics(_lyrics);
    DesktopLyricController.instance.start(player);
    setState(() => _desktopLyricEnabled = true);
    await PreferencesService.saveDesktopLyricEnabled(true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;

    // Click from the notification bar to return to the foreground: synchronize the status of the UI and the background player
    // (After switching songs/pausing in the notification bar, the player status of the handler may be inconsistent with the UI display)
    // ⚠️ `player` is a late non-empty field, `!= null` is always true (access is thrown when not initialized)
    // LateInitializationError instead of returning null), so there is no short judgment here.
    if (_isBackgroundMode) {
      setState(() {
        isPlaying = player.state.playing;
        position = player.state.position;
        duration = player.state.duration;
      });
      _updateBackgroundItem();
    }

    // Background playback: The user returns from the system settings and rechecks the notification permission; if it has been granted, it will be automatically enabled.
    if (_backgroundPlayPendingPermission) {
      _backgroundPlayPendingPermission = false;
      _resumeBackgroundPlayPermissionCheck();
    }

    // Desktop lyrics: permission review or status synchronization
    if (_desktopLyricPendingPermission) {
      _desktopLyricPendingPermission = false;
      _resumeDesktopLyricPermissionCheck();
    } else {
      // Synchronize the switch status with the actual display status of the native layer to avoid status inconsistency
      _syncDesktopLyricState();
    }
  }

  Future<void> _resumeBackgroundPlayPermissionCheck() async {
    bool granted = false;
    try {
      final status = await Permission.notification.status;
      granted = status.isGranted;
    } catch (e) {
      granted = false;
    }
    if (!granted) return;
    if (!mounted) return;
    await _enableBackgroundMode();
  }

  Future<void> _resumeDesktopLyricPermissionCheck() async {
    final granted = await DesktopLyricService.instance.checkPermission();
    if (!granted) return;
    if (!mounted) return;
    await _enableDesktopLyric();
  }

  /// Synchronize the local switch status and the actual display status of the native layer floating
  /// window
  ///
  /// Key fix: When the local switch is ON but the native layer floating window is recycled by the
  /// system (isShowing=false), the floating window is automatically re-created and the current
  /// lyrics are pushed to avoid "disappearing for no reason after opening".
  Future<void> _syncDesktopLyricState() async {
    if (!mounted) return;
    final actuallyShowing = await DesktopLyricService.instance.isShowing();
    if (!mounted) return;
    if (_desktopLyricEnabled && !actuallyShowing) {
      // The switch is ON but the floating window is recycled by the system → automatically restored
      await _enableDesktopLyric();
    } else if (!_desktopLyricEnabled && actuallyShowing) {
      // The switch is OFF but the floating window is still displayed → actively closed
      await DesktopLyricService.instance.hide();
    }
  }

  /// Synchronize the current lyrics line to the floating window (updated by DesktopLyricController
  /// independently managed, only status synchronization is done here)
  void _updateDesktopLyric() {
    // Desktop lyrics updates are managed independently by DesktopLyricController
    // This method is reserved for backward compatibility and may be removed in the future
  }



  /// Get the current lyrics line that should be displayed
  LyricLine? _getCurrentLyricLine() {
    if (_lyrics == null || _lyrics!.isEmpty) return null;
    final index = LyricParser.findCurrentLineIndex(_lyrics!, _lyricPosition);
    if (index < 0 || index >= _lyrics!.length) return null;
    return _lyrics![index];
  }

  /// Build single-line lyrics display (support word-by-word highlighting)
  Widget _buildSingleLineLyrics(Color accent, ThemeData theme, bool isDark) {
    if (_lyricsDisplayMode != 1) return const SizedBox.shrink();
    final line = _getCurrentLyricLine();
    return GestureDetector(
      onTap: _showLyricsPanel,
      child: SizedBox(
        width: double.infinity,
        height: 44,
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 300),
          // The PV/ECHO singing effect for a single line of lyrics should be displayed upward across the cover card: Default
          // The Stack and SizeTransition of layoutBuilder will overflow due to their own cropping.
          // Special effect cropping - customize the Stack without cropping here, and change the transition to fade in + slight
          // Move up (Transform does not crop, the look and feel is close to the original size transition).
          layoutBuilder: (currentChild, previousChildren) => Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            children: <Widget>[...previousChildren, ?currentChild],
          ),
          transitionBuilder: (child, animation) => FadeTransition(
            opacity: animation,
            child: Transform.translate(
              offset: Offset(0, 8 * (1 - animation.value)),
              child: child,
            ),
          ),
          child: line != null
              ? SizedBox(
                  key: ValueKey<String>(line.text),
                  width: double.infinity,
                  height: 44,
                  child: Center(
                    child: SingleLineLyricSweep(
                      lyrics: _lyrics!,
                      position: _lyricPosition,
                      accentColor: accent,
                      style: _lyricStyle,
                      isPlaying: isPlaying,
                    ),
                  ),
                )
              : _isLoadingLyrics
                  ? SizedBox(
                      key: const ValueKey('loading'),
                      width: double.infinity,
                      child: Center(
                        child: SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2, color: accent),
                        ),
                      ),
                    )
                  : SizedBox(
                      key: const ValueKey('empty'),
                      width: double.infinity,
                      child: Text(
                        _lyricsWerePlaceholder
                            ? L10n.of(context).ui_instrumental_track_hint
                            : L10n.of(context).ui_no_lyrics_found,
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: (isDark ? Colors.white : theme.colorScheme.onSurface).withValues(alpha: 0.35),
                        ),
                      ),
                    ),
        ),
      ),
    );
  }

  /// Build artwork or full inline lyrics view
  Widget _buildArtworkOrLyrics(Color accent, ThemeData theme, bool isDark) {
    if (_lyricsDisplayMode == 2 || _lyricsDisplayMode == 3) {
      // Immersive state (mode 3): Lyrics cover the entire area, without card background and height limit——
      // The half-screen set is "a frame embedded in the playback page". What is needed for immersion is only the lyrics and background.
      final immersive = _lyricsDisplayMode == 3;
      final lyricsChild = _isLoadingLyrics
          ? const Center(child: CircularProgressIndicator())
          : (_lyrics != null && _lyrics!.isNotEmpty
              ? LyricsViewWidget(
                  lyrics: _lyrics!,
                  position: _lyricPosition,
                  accentColor: accent,
                  style: _lyricStyle,
                  isPlaying: isPlaying,
                  onSeek: (d) => player.seek(d),
                )
              : _buildInlineNoLyrics(theme, isDark, accent));
      if (immersive) {
        // Immersive state: Click on the blank space to call up/collapse the UI (the click on the lyrics line itself jumps by
        // LyricsViewWidget handles it internally and will not conflict with outer gestures).
        //
        // ⚠️ You cannot include SizedBox.expand here: the caller directly puts this widget in the immersive state
        // Hang under Expanded (see _buildNormalScreenLayout), the height is already limited; and half screen
        // That path is the Column with unbounded height in SingleChildScrollView. Forced expansion will cause collision.
        // 「unbounded height」。
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: _toggleImmersiveChrome,
          child: lyricsChild,
        );
      }
      return GestureDetector(
        onDoubleTap: _showLyricsPanel,
        onLongPress: _showEqualizerSheet,
        child: Container(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.35,
          ),
          decoration: BoxDecoration(
            color: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.03),
            borderRadius: BorderRadius.circular(20),
          ),
          child: lyricsChild,
        ),
      );
    }

    // Show cover (mode 0 / 1)
    return Stack(
      alignment: Alignment.center,
      children: [
        AudioArtworkWidget(
          audioId: _currentId,
          audioPath: _currentPath,
          accentColor: accent,
          isPlaying: isPlaying,
          onDoubleTap: _showLyricsPanel,
          onLongPress: _showEqualizerSheet,
        ),
        if ((isBuffering || _isWaitingForCache) && widget.isRemote)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            decoration: BoxDecoration(
              color: Colors.black54,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)),
                const SizedBox(width: 8),
                Text(L10n.of(context).ui_caching, style: const TextStyle(color: Colors.white, fontSize: 13)),
              ],
            ),
          ),
      ],
    );
  }

  /// "No lyrics" prompt in inline mode
  Widget _buildInlineNoLyrics(ThemeData theme, bool isDark, Color accent) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Broken.document,
              size: 48,
              color: (isDark ? Colors.white : theme.colorScheme.onSurface).withValues(alpha: 0.2),
            ),
            const SizedBox(height: 12),
            Text(
              _lyricsWerePlaceholder
                  ? L10n.of(context).ui_instrumental_track_hint
                  : L10n.of(context).ui_no_lyrics_found,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: (isDark ? Colors.white : theme.colorScheme.onSurface).withValues(alpha: 0.5),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              L10n.of(context).ui_lyrics_auto_load_hint,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: (isDark ? Colors.white : theme.colorScheme.onSurface).withValues(alpha: 0.35),
              ),
            ),
            if (_lyricDiag != null)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  _lyricDiag!,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 10,
                    height: 1.4,
                    color: (isDark ? Colors.white : theme.colorScheme.onSurface).withValues(alpha: 0.28),
                  ),
                ),
              ),
            const SizedBox(height: 16),
            TextButton.icon(
              onPressed: _showLyricSearchDialog,
              icon: const Icon(Icons.search_rounded, size: 18),
              label: Text(L10n.of(context).ui_search_lyrics_online, style: const TextStyle(fontWeight: FontWeight.w600)),
              style: TextButton.styleFrom(
                foregroundColor: accent,
                backgroundColor: accent.withValues(alpha: 0.1),
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              ),
            ),
            const SizedBox(height: 12),
            TextButton.icon(
              onPressed: _selectLyricFile,
              icon: const Icon(Icons.folder_open_rounded, size: 18),
              label: Text(L10n.of(context).ui_select_lyrics_file, style: const TextStyle(fontWeight: FontWeight.w600)),
              style: TextButton.styleFrom(
                foregroundColor: accent,
                backgroundColor: accent.withValues(alpha: 0.1),
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// current lyric animation style localized name (more-menu subtitle).
  String _lyricStyleLabel() {
    final l10n = L10n.of(context);
    switch (_lyricStyle) {
      case LyricAnimationStyle.classic:
        return l10n.lyric_style_classic;
      case LyricAnimationStyle.typewriter:
        return l10n.lyric_style_typewriter;
      case LyricAnimationStyle.meteor:
        return l10n.lyric_style_meteor;
      case LyricAnimationStyle.pv:
        return l10n.lyric_style_pv;
      case LyricAnimationStyle.echo:
        return l10n.lyric_style_echo;
      case LyricAnimationStyle.drop:
        return l10n.lyric_style_drop;
      case LyricAnimationStyle.burst:
        return l10n.lyric_style_burst;
      case LyricAnimationStyle.cube:
        return l10n.lyric_style_cube;
      case LyricAnimationStyle.punch:
        return l10n.lyric_style_punch;
      case LyricAnimationStyle.wave:
        return l10n.lyric_style_wave;
      case LyricAnimationStyle.mixed:
        return l10n.lyric_style_mixed;
    }
  }

  /// Real-time preview of the lyrics offset dialog: only the memory is changed (not saved to disk),
  /// single-line/inline/full-screen lyrics are immediately rendered according to the new offset;
  /// when canceled, the dialog will be restored with the original value callback.
  void _previewLyricOffset(int ms) {
    DesktopLyricController.instance.setOffsetMs(ms);
    if (!mounted || ms == _lyricOffsetMs) return;
    setState(() => _lyricOffsetMs = ms);
  }

  /// Open the lyrics settings page (Desktop Lyrics/Lyric Color/Lyric Offset/Online Search/Local
  /// Import).
  void _showLyricSettingsPage() {
    Navigator.of(context)
        .push(
          MaterialPageRoute(
            builder: (_) => LyricSettingsPage(
              desktopLyricEnabled: _desktopLyricEnabled,
              onToggleDesktopLyric: _toggleDesktopLyric,
              onSearchOnlineLyrics: _showLyricSearchDialog,
              onImportLocalLyrics: _selectLyricFile,
              songPath: _currentPath,
              songTitle: _currentTitle,
              onPreviewLyricOffset: _previewLyricOffset,
            ),
          ),
        )
        .then((_) {
          // The settings page can change the desktop lyrics switch/lyrics offset/animation style, and synchronize the local status after returning.
          if (!mounted) return;
          setState(() {
            _desktopLyricEnabled =
                PreferencesService.getDesktopLyricEnabled();
            _lyricStyle = LyricAnimationStyle.fromName(
                PreferencesService.getLyricAnimationStyleName());
          });
          _refreshLyricOffset();
          // The settings page can also change the "three colors": when the desktop lyrics are being displayed, the new color must be pushed to
          // Native layer, otherwise the lyrics will not change color until the desktop is reopened next time (it doesn’t look like it takes effect).
          if (_desktopLyricEnabled &&
              DesktopLyricController.instance.isRunning) {
            final colors = _getDesktopLyricColors();
            DesktopLyricController.instance.setColors(
              highlightColor: colors[0],
              normalColor: colors[1],
            );
          }
        });
  }

  /// "Full screen display" entrance (double-click the cover / click on a single line of lyrics /
  /// select "Full screen" from the menu to share).
  ///
  /// The early implementation was to push a true full-screen route; now it is changed to
  /// **immersive state on this page**: hide the playback control and waveform, leaving only the
  /// lyrics and background, click on the blank space to call up the UI, and automatically hide it
  /// after 2 seconds. Background gradients and particle animations are always retained (immersion
  /// only hides the controls, not the background).
  void _showLyricsPanel() {
    _enterImmersive();
  }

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
            content: Text(L10n.of(context).ui_sleep_timer_end, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
            backgroundColor: Colors.deepPurpleAccent,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
        );
        // Close the player interface
        Navigator.of(context).pop();
        setState(() {
          _sleepTimerMinutes = null;
          _sleepTimerEndTime = null;
        });
      }
      _sleepTimer = null;
    });
    setState(() {
      _sleepTimerMinutes = minutes;
      _sleepTimerEndTime = DateTime.now().add(Duration(minutes: minutes));
    });
  }

  /// Cancel the sleep timer that has been set.
  void _cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    if (mounted) {
      setState(() {
        _sleepTimerMinutes = null;
        _sleepTimerEndTime = null;
      });
    } else {
      _sleepTimerMinutes = null;
      _sleepTimerEndTime = null;
    }
  }

  /// Displays the custom minutes input dialog box.
  Future<void> _showCustomSleepTimerInput() async {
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
            Text(L10n.of(context).msg47cab5ae, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 18)),
          ],
        ),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.number,
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            hintText: L10n.of(context).ui_enter_minutes,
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
            child: Text(L10n.of(context).ui_cancel, style: const TextStyle(color: Colors.white70)),
          ),
          TextButton(
            onPressed: () {
              final value = int.tryParse(controller.text.trim());
              if (value != null && value > 0) {
                Navigator.pop(context, value);
              }
            },
            child: Text(L10n.of(context).ui_confirm, style: const TextStyle(color: Colors.deepPurpleAccent, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
    controller.dispose();
    if (minutes != null && mounted) {
      _setSleepTimer(minutes);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(L10n.of(context).ui_sleep_timer_set(minutes), style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
          backgroundColor: Colors.deepPurpleAccent,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      );
    }
  }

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
            Text(l10n.msg47cab5ae, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 18)),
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
                    content: Text(l10n.ui_sleep_timer_set(mins), style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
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
              title: Text(l10n.msgf1d4ff50, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w500)),
              trailing: const Icon(Icons.chevron_right_rounded, color: Colors.white54),
              onTap: () {
                Navigator.pop(context);
                _showCustomSleepTimerInput();
              },
            ),
            if (isTimerActive)
              ListTile(
                leading: const Icon(Icons.cancel_outlined, color: Colors.redAccent),
                title: Text(l10n.ui_cancel, style: const TextStyle(color: Colors.redAccent, fontWeight: FontWeight.w500)),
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

  // ─── Equalizer status (mpv built-in equalizer filter)───────────────────────────
  final AudioEqualizerService _eqService = AudioEqualizerService();
  int _eqRetryCount = 0;
  EqPreset _eqPreset = EqPreset.flat;

  /// Apply saved equalizer presets (recalled before/after every time you open audio). Use mpv's
  /// built-in equalizer audio filter, which is processed directly in the libmpv pipeline and is
  /// common to all devices.
  ///
  /// Fix (Feedback #1): Previously, attach was only attempted during the first _initEqualizer. If
  /// player.platform was not ready at that time (not NativePlayer), the entire section was skipped
  /// and _eqReady was permanently set to false. As a result, subsequent click presets also failed
  /// silently because _nativePlayer was null (restarting is required to take effect).
  ///
  /// Fix (Feedback #2): Equalizer not working in audio player. The video player attaches the af
  /// filter before open, and it is applied when mpv initializes the audio chain, so it takes
  /// effect; while this player previously attached it after the open was successful, dynamically
  /// modifying af during playback on Android often does not take effect. Now changed to: ①
  /// Re-attach to the current platform every time it is played (to prevent old references caused by
  /// changes in the player instance); ② The attach timing is moved forward before open (consistent
  /// with the video player, af takes effect with the audio chain initialization); ③ Limited retries
  /// (up to 3 times) when the platform is not ready to avoid infinite recursion.
  Future<void> _initEqualizer() async {
    try {
      final platform = player.platform;
      if (platform is NativePlayer) {
        _eqRetryCount = 0;
        // Re-attach to the current platform each time it is played
        await _eqService.attach(platform);
        // Restore the last used preset on each playback (overriding the edge case where af is reset after open)
        final savedKey = PreferencesService.getAudioEqPreset();
        _eqPreset = savedKey.isNotEmpty
            ? EqPresetExtension.fromKey(savedKey)
            : EqPreset.flat;
        await _eqService.applyPreset(_eqPreset);
      } else {
        // platform is not ready yet: limited retries to avoid infinite recursion
        if (_eqRetryCount < 3) {
          _eqRetryCount++;
          await Future.delayed(const Duration(milliseconds: 300));
          if (mounted) _initEqualizer();
        } else {
          debugPrint('[EQ] Equalizer initialization retries exhausted, skipped');
        }
      }
    } catch (e) {
      debugPrint('[EQ] Initialization failed: $e');
    }
  }

  /// Releases the equalizer resources and destroys the player (only called when playback is
  /// completely stopped, background mode is retained to avoid changing back to Flat).
  ///
  /// ⚠️ The iron law of sequence: you must ** wait for the equalizer to be unbound** before
  /// `player.dispose()`. `detach()` requires `setProperty('af','')` internally, while media_kit's
  /// `setProperty` has internal `await` (waiting for player initialization) and does not hold
  /// locks; the old implementation is detach after `player.dispose()` ⇒ Make a native call to the
  /// released mpv ctx = use-after-free ⇒ CRASH_NATIVE (Dart cannot get the stack, and the report
  /// only reads "Not provided by the system" trace").
  void _disposePlayerAfterEqDetach() {
    final target = player;
    // ⚠️ First declare invalid and then destroy it asynchronously: delayed diagnosis of `MpvAudioOutputService` (read back after 3s/8s
    // mpv attribute) may be holding this player, and the **naked native call** issued by it after destruction is
    // use-after-free ⇒ CRASH_NATIVE (There is no stack on the Dart side, and the report only reads "The system does not provide trace").
    MpvAudioOutputService.abandon(target);
    unawaited(
      _eqService.detach().whenComplete(() {
        try {
          target.dispose();
        } catch (_) {}
      }),
    );
  }

  /// Sound effects and equalizer panel: consistent with the lyrics display button, pops up from the
  /// bottom (showModalBottomSheet).
  ///
  /// "Audio Output (AO) Mode" and "Equalizer Preset" are presented in drop-down boxes: click to
  /// expand all options and automatically collapse them after selection. In the collapsed state,
  /// only the currently selected items are displayed.
  ///
  /// The tune button (`onShowEqualizer`) and the three-point menu on the player page both use this
  /// method. The status source is the same ([_eqPreset] + `PreferencesService`), and the two
  /// entrances are naturally synchronized in both directions.
  void _showEqualizerSheet() {
    final mediaQuery = MediaQuery.of(context);
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E1E2E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setModalState) {
          return DefaultTextStyle(
            style: const TextStyle(color: Colors.white),
            child: Padding(
              padding: EdgeInsets.only(
                top: 20,
                bottom: 20 + mediaQuery.padding.bottom,
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: mediaQuery.size.height * 0.75,
                ),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // ── Title ──
                      Row(
                        children: [
                          const Icon(Icons.equalizer_rounded, color: Colors.deepPurpleAccent),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              L10n.of(context).msgb7c87215,
                              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 18),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      // ── Audio output (AO) compatibility mode (compatible with root-free audio software) ──
                      Text(L10n.of(dialogContext).audio_opensles_title, style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 2),
                      Text(L10n.of(dialogContext).audio_opensles_desc, style: const TextStyle(color: Colors.white54, fontSize: 11)),
                      const SizedBox(height: 8),
                      // The stall name (Auto/AudioTrack/OpenSL ES) is the product/technology name,
                      // Each language is not translated, so l10n is deliberately not entered; the drop-down box is closed and only displays the current
                      // gear, after switching, it will take effect immediately on the player currently playing (see
                      // _applyAudioOutputToReusedPlayer）。
                      _aoModeDropdown(setModalState),
                      const SizedBox(height: 12),
                      // ── Equalizer preset (effective in real time) ──
                      Text(L10n.of(dialogContext).eq_presets, style: const TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 8),
                      _eqPresetDropdown(setModalState),
                      const SizedBox(height: 16),
                      // ── Playback speed ──
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(L10n.of(dialogContext).msgc16eed0e, style: const TextStyle(color: Colors.white70, fontSize: 15)),
                          Text('${_playbackSpeed.toStringAsFixed(2)}x', style: const TextStyle(color: Colors.deepPurpleAccent, fontWeight: FontWeight.bold, fontSize: 15)),
                        ],
                      ),
                      Slider(
                        value: _playbackSpeed,
                        min: 0.5,
                        max: 2.0,
                        divisions: 15,
                        activeColor: Colors.deepPurpleAccent,
                        onChanged: (v) {
                          setModalState(() => _playbackSpeed = v);
                          setState(() {});
                          player.setRate(v);
                        },
                      ),
                      const SizedBox(height: 8),
                      // ── Tone ──
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(L10n.of(dialogContext).ui_pitch_adjustment, style: const TextStyle(color: Colors.white70, fontSize: 15)),
                          Text('${_pitch.toStringAsFixed(2)}x', style: const TextStyle(color: Colors.deepPurpleAccent, fontWeight: FontWeight.bold, fontSize: 15)),
                        ],
                      ),
                      Slider(
                        value: _pitch,
                        min: 0.5,
                        max: 1.5,
                        divisions: 10,
                        activeColor: Colors.deepPurpleAccent,
                        onChanged: (v) {
                          setModalState(() => _pitch = v);
                          setState(() {});
                          player.setPitch(v);
                        },
                      ),
                      const SizedBox(height: 12),
                      // ── Reset ──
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
                            setModalState(() {
                              _playbackSpeed = 1.0;
                              _pitch = 1.0;
                              _eqPreset = EqPreset.flat;
                            });
                            setState(() {});
                            player.setRate(1.0);
                            player.setPitch(1.0);
                            _eqService.reset();
                            PreferencesService.saveAudioEqPreset('flat');
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// Audio output (AO) gear hot application.
  ///
  /// The tag uses a technical name (`AudioTrack` / `OpenSL ES`), which is not translated in each
  /// language, so it is not included in l10n. Immediately applies the AO gear to the currently
  /// playing Player.
  ///
  /// Two scenarios where you must walk it:
  /// 1. The user switches gears on the equalizer panel - only the preference will not change the sense of hearing (AO is audio
  /// Output path, not sound quality), it must be hot applied to be "effective";
  /// 2. Reuse the existing Player (`existingPlayer` / background player) to enter this page - this path
  /// **Not passing** `configureBeforeOpen`, the gear was completely disabled before.
  ///
  /// Abnormal swallowing during the entire process: The application of gears must not affect normal
  /// playback; the diagnostic log is handled internally by the service.
  void _applyAudioOutputToReusedPlayer(String tag) {
    try {
      unawaited(MpvAudioOutputService.applyToRunningPlayer(
        player,
        mode: PreferencesService.getAudioOutputMode(),
        tag: tag,
      ));
    } catch (_) {
      // Ignore: Failure to apply gears should not affect playback
    }
  }

  /// Semantics (real machine actual test draft, see [MpvAoMode]): `Auto (AudioTrack)` / `AudioTrack
  /// 16-bit` = chain `audiotrack,opensles` + fixed session number + session broadcast ⇒ Root-free
  /// audio software can take over; `OpenSL ES` = chain `opensles,audiotrack`, session number is
  /// assigned by the system ⇒ **cannot** be taken over by audio software (only used as a cover when
  /// audiotrack cannot be built). Dropdown box form: Only the current gear is displayed in the
  /// collapsed state. Click to expand all gears and automatically collapse after selection (default
  /// behavior of DropdownButton), replacing the original two rows of gear chips.
  Widget _aoModeDropdown(StateSetter setModalState) {
    final current = PreferencesService.getAudioOutputMode();
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: const Color(0xFF2A2A3E),
        borderRadius: BorderRadius.circular(12),
      ),
      child: DropdownButton<MpvAoMode>(
        value: current,
        isExpanded: true,
        underline: const SizedBox.shrink(),
        dropdownColor: const Color(0xFF2A2A3E),
        iconEnabledColor: Colors.white70,
        style: const TextStyle(color: Colors.white, fontSize: 13),
        items: [
          for (final mode in MpvAoMode.values)
            DropdownMenuItem(
              value: mode,
              child: Text(mode.label, style: const TextStyle(fontSize: 13, color: Colors.white)),
            ),
        ],
        onChanged: (mode) {
          if (mode == null || mode == current) return;
          setModalState(() {});
          PreferencesService.saveAudioOutputMode(mode);
          // ⚠️ Must be applied **immediately** to the player being played: the gear is changed to AO (audio output)
          // path), only takes effect when the audio output is reconstructed. Only save preferences without applying them, "switch gears" in
          // There will be no change in the sense of hearing (AO is not the sound quality), and the somatosensory function will be invalid - real machine feedback
          // "Switching through 4 modes has no effect." There will be a very brief tone during hot switching.
          _applyAudioOutputToReusedPlayer('audio-switch');
          // Synchronize page side status: open from any entrance (tune button/three-dot menu) next time
          // The panels all read the same preference, consistent both ways.
          setState(() {});
        },
      ),
    );
  }

  /// Equalizer preset drop-down box: Only the current preset is displayed in the collapsed state.
  /// Click to expand all and automatically collapse after selection; selection will be applied to
  /// the mpv built-in equalizer in real time and set preferences.
  Widget _eqPresetDropdown(StateSetter setModalState) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: const Color(0xFF2A2A3E),
        borderRadius: BorderRadius.circular(12),
      ),
      child: DropdownButton<EqPreset>(
        value: _eqPreset,
        isExpanded: true,
        underline: const SizedBox.shrink(),
        dropdownColor: const Color(0xFF2A2A3E),
        iconEnabledColor: Colors.white70,
        style: const TextStyle(color: Colors.white, fontSize: 13),
        items: [
          for (final preset in EqPreset.values)
            DropdownMenuItem(
              value: preset,
              child: Text(
                preset.labelL10n(L10n.of(context)),
                style: const TextStyle(fontSize: 13, color: Colors.white),
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: (preset) {
          if (preset == null || preset == _eqPreset) return;
          setModalState(() => _eqPreset = preset);
          setState(() {});
          // mpv built-in equalizer real-time application
          _eqService.applyPreset(preset);
          PreferencesService.saveAudioEqPreset(preset.key);
        },
      ),
    );
  }

  // ─── Background mode ─────────────────────────────────────────────────────

  /// Build MediaItem for the current song for the notification.
  MediaItem _buildMediaItem(int index, {Uri? artUri}) {
    final song = _allSongs.isNotEmpty ? _allSongs[index] : null;
    Duration? songDuration;
    final durationMs = song?.duration;
    if (durationMs != null) {
      songDuration = Duration(milliseconds: durationMs);
    } else if (index == _currentIndex && duration != Duration.zero) {
      songDuration = duration;
    }
    final rawArtist = song?.artist ?? widget.artist;
    final rawAlbum = song?.album ?? '';
    final unknownLabel = L10n.of(context).msg5e32276d;
    final displayArtist =
        (FileUtils.isUnknownArtist(rawArtist) || rawArtist.trim() == unknownLabel)
            ? (_tagArtistFallback ?? unknownLabel)
            : rawArtist;
    return MediaItem(
      id: song?.data ?? widget.audioPath,
      title: song?.title ?? widget.title,
      artist: displayArtist,
      album: rawAlbum.isEmpty ? L10n.of(context).ui_single : rawAlbum,
      artUri: artUri,
      duration: songDuration,
    );
  }

  void _updateBackgroundItem() async {
    final baseItem = _buildMediaItem(_currentIndex);
    // ⚠️ Must bring the queue subscript: automatic song switching in the background relies on it for positioning (cannot rely on MediaItem equality, see handler)
    getAudioHandler().updateCurrentItem(baseItem, index: _currentIndex);

    // Asynchronously fetch high-fidelity artwork and update notification once ready
    final song = _allSongs.isNotEmpty ? _allSongs[_currentIndex] : null;
    if (song != null && song.id > 0) {
      try {
        final artUri = await getArtworkUri(song.id);
        if (artUri != null && mounted) {
          final updatedItem = _buildMediaItem(_currentIndex, artUri: artUri);
          getAudioHandler().updateCurrentItem(
            updatedItem,
            index: _currentIndex,
          );
        }
      } catch (e) {
        debugPrint('[Z3nF113] Failed to load background artwork: $e');
      }
    }
  }

  void _startBackgroundMode() async {
    final queue = _allSongs.isNotEmpty
        ? List.generate(_allSongs.length, (i) => _buildMediaItem(i))
        : [_buildMediaItem(0)];

    final handler = getAudioHandler();
    handler.attach(
      player: player,
      queue: queue,
      currentIndex: _currentIndex,
      // Save a snapshot of the original queue: use it to restore the playlist when re-entering this page from the notification bar/category page,
      // Avoid "the next song is outside the playlist" (issue #34)
      songQueue: _allSongs,
    );
    // ⚠️ Must register "This page still owns this player". The audio page has never been registered before (only the video page is registered),
    // Therefore, when background playback is enabled on the video side and the old player is attached, it will be destroyed directly as an "unowned object".
    // And the audio page/desktop lyrics are still using it ⇒ use-after-free ⇒ CRASH_NATIVE
    // (User feedback 2026-09-27: "After both audio and video are enabled for background playback, the video will crash and exit").
    handler.markForegroundHolds(player);
    // Skip callback so notification controls update the screen's index
    handler.setSkipCallback(_onBackgroundSkip);

    _updateBackgroundItem();
  }

  void _onBackgroundSkip(int idx) {
    if (!mounted) return;
    setState(() {
      _currentIndex = idx;
      position = Duration.zero;
      duration = Duration.zero;
    });
    _openTrack();
    _updateBackgroundItem();
  }

  void _handleBackgroundToggle(BuildContext ctx, [VoidCallback? onSheetState]) {
    if (_isBackgroundMode) {
      _toggleBackgroundMode();
      // The dialog remains open when background playback is turned off. You need to actively refresh the switch status in the dialog.
      onSheetState?.call();
    } else {
      Navigator.pop(ctx);
      _toggleBackgroundMode();
    }
  }

  Future<void> _toggleBackgroundMode() async {
    if (_isBackgroundMode) {
      // Turn off — stop background handler to completely clear the notification,
      // but do NOT dispose the player because we want it to keep playing in the foreground!
      // Note: Do not pause the player, keep the current playing status unchanged
      getAudioHandler().stopNotification();
      setState(() => _isBackgroundMode = false);
      await PreferencesService.saveAudioBackgroundPlay(false);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(L10n.of(context).msg50c1b248),
            backgroundColor: Colors.blueGrey,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
        );
      }
      return;
    }

    // Turn on — request notification permission dynamically on Android 13+
    // Share [BackgroundPlayPermission] with video player (permission request + not granted prompt),
    // Ensure that the copywriting and judgment at both ends are consistent.
    final notifGranted = await BackgroundPlayPermission.ensureGranted(context);
    if (!notifGranted) {
      // Mark waiting for permission to be granted; it will be rechecked and turned on automatically after the user returns from the system settings.
      _backgroundPlayPendingPermission = true;
      return;
    }

    // After Android 13+ permission is granted, you need to wait for the system registration to be completed.
    // Otherwise audio_service's call to startForegroundService may fail because the permissions are not valid.
    if (Platform.isAndroid) {
      await Future.delayed(const Duration(milliseconds: 500));
    }

    await _enableBackgroundMode();
  }

  /// Actually start background playback (called under the premise that notification permission has
  /// been granted)
  Future<void> _enableBackgroundMode() async {
    // Only old subscriptions and player references are cleared, stopNotification() is not called.
    // stopNotification() will emit idle status causing audio_service to call stopForeground(),
    // Subsequently attach() emit ready status needs to be re-startForeground().
    // The stop→start race condition on some ROM will cause the foreground service notification not to be displayed.
    // detach() Only clears the Dart side status, without notifying the system layer to stop, to avoid race conditions.
    getAudioHandler().detach();

    // A small delay to ensure the OS registers the permission before we display the notification
    await Future.delayed(const Duration(milliseconds: 300));

    if (!mounted) return;

    _startBackgroundMode();
    setState(() => _isBackgroundMode = true);
    await PreferencesService.saveAudioBackgroundPlay(true);

    // Safety net: re-emit playbackState after a delay of 800ms.
    // The first emit of attach() may not successfully create the notification due to startForeground race/permission delay.
    // Re-emit will trigger native side retry enterPlayingState().
    Future.delayed(const Duration(milliseconds: 800), () {
      if (mounted && _isBackgroundMode) {
        getAudioHandler().reattachState();
      }
    });

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(L10n.of(context).msg6d16d396),
          backgroundColor: Colors.deepPurpleAccent,
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      );
    }

    // Diagnostic test: check whether the notification bar is really effective after a 1.5 second delay
    // audio_service may be caused by ROM limitations on some devices (battery optimization, notification channel disabled)
    // The foreground service cannot display notifications, but the code does not throw errors. Proactively detect and prompt users.
    _diagnoseNotificationEffectiveness();
  }

  /// Diagnose whether the notification bar actually works.
  ///
  /// For implementation, see [BackgroundPlayPermission.diagnose] (shares the same set of detections
  /// with the video player), ensuring that the prompts on both ends are consistent when
  /// "notification permission is denied/notification channel is disabled/foreground service is not
  /// started."
  Future<void> _diagnoseNotificationEffectiveness() async {
    await BackgroundPlayPermission.diagnose(
      context,
      isActive: () => mounted,
      onReattach: () async {
        if (mounted) _startBackgroundMode();
      },
    );
  }

  void _showMoreMenu() {
    final mediaQuery = MediaQuery.of(context);
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E1E2E),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => Padding(
          padding: EdgeInsets.only(
            top: 20,
            bottom: 20 + mediaQuery.padding.bottom,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: mediaQuery.size.height * 0.75,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // ── Play in Background ────────────────────────────────────────────
                  ListTile(
                    leading: Icon(
                      Icons.headphones_rounded,
                      color: _isBackgroundMode ? Colors.greenAccent : Colors.white,
                    ),
                    title: Text(
                      L10n.of(context).msg29eed1da,
                      style: TextStyle(
                        color: _isBackgroundMode ? Colors.greenAccent : Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    trailing: Switch(
                      value: _isBackgroundMode,
                      activeColor: Colors.greenAccent,
                      onChanged: (_) {
                        _handleBackgroundToggle(ctx, () => setSheet(() {}));
                      },
                    ),
                    onTap: () {
                      _handleBackgroundToggle(ctx, () => setSheet(() {}));
                    },
                  ),
                  // ── Lyrics settings (desktop lyrics / animation style / search / import unified entrance) ──────
                  ListTile(
                    leading: const Icon(Icons.music_note_rounded,
                        color: Colors.white),
                    title: Text(
                      L10n.of(context).lyric_settings,
                      style: const TextStyle(
                          color: Colors.white, fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      _lyricStyleLabel(),
                      style: const TextStyle(
                          color: Colors.white54, fontSize: 12),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded,
                        color: Colors.white54),
                    onTap: () {
                      Navigator.pop(ctx);
                      _showLyricSettingsPage();
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.tune_rounded, color: Colors.white),
                    title: Text(L10n.of(context).msgb7c87215, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
                    onTap: () {
                      Navigator.pop(ctx);
                      _showEqualizerSheet();
                    },
                  ),
                  ListTile(
                    leading: Icon(Broken.timer, color: _sleepTimer != null && _sleepTimer!.isActive ? Colors.deepPurpleAccent : Colors.white),
                    title: Text(L10n.of(context).msg47cab5ae, style: TextStyle(color: _sleepTimer != null && _sleepTimer!.isActive ? Colors.deepPurpleAccent : Colors.white, fontWeight: FontWeight.w600)),
                    subtitle: (_sleepTimer != null && _sleepTimer!.isActive && _sleepTimerEndTime != null)
                        ? Text(
                            L10n.of(context).ui_minutes_format(_sleepTimerEndTime!.difference(DateTime.now()).inMinutes.clamp(0, 9999)),
                            style: const TextStyle(color: Colors.white54, fontSize: 12),
                          )
                        : null,
                    onTap: () {
                      Navigator.pop(ctx);
                      _showSleepTimerDialog();
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.info_outline_rounded, color: Colors.white),
                    title: Text(L10n.of(context).msgfc449780, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
                    subtitle: Text(_currentPath, style: const TextStyle(color: Colors.white54, fontSize: 12), maxLines: 1, overflow: TextOverflow.ellipsis),
                    onTap: () => Navigator.pop(ctx),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final accent = theme.colorScheme.primary;

    SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
    ));

    // ⚠️ Use local variables to inherit Scaffold and then apply PopScope (instead of directly
    // `return PopScope(child: Scaffold(...))`): The latter takes the entire Scaffold subtree
    // Rearrange +2 indentation, diff expansion, and also change the content in LayoutBuilder
    // `return _buildXxxLayout(...)` Push past 80 columns, forcing an extra line break hunk.
    final scaffold = Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: theme.scaffoldBackgroundColor,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Background Soft Glow
          Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: isDark
                    ? [
                        accent.withValues(alpha: 0.2),
                        theme.scaffoldBackgroundColor,
                        theme.scaffoldBackgroundColor,
                      ]
                    : [
                        accent.withValues(alpha: 0.12),
                        theme.scaffoldBackgroundColor,
                        theme.scaffoldBackgroundColor,
                      ],
              ),
            ),
          ),
          // Floating Particles
          AudioParticlesWidget(isPlaying: isPlaying, accentColor: accent),
          // Main Layout Matching Screenshot 2
          SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final screenWidth = constraints.maxWidth;
                final screenHeight = constraints.maxHeight;
                final aspectRatio = screenWidth / screenHeight;
                final isWideScreen = aspectRatio > 1.8;

                if (isWideScreen) {
                  return _buildWideScreenLayout(context, accent, theme, isDark);
                } else {
                  return _buildNormalScreenLayout(context, accent, theme, isDark);
                }
              },
            ),
          ),
        ],
      ),
    );
    return PopScope(
      // In the immersive state, the system return key first exits full screen (returns to half-screen display) instead of exiting the player page;
      // After exiting, press it again to return to pop up normally. Non-immersive behavior remains unchanged.
      canPop: !_immersive,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _immersive) _exitImmersive();
      },
      child: scaffold,
    );
  }

  /// Put away a section of UI in the immersive state: fade + height shrink (the parent layout will
  /// give way, and the lyrics area will automatically fill up). The non-immersive state is returned
  /// as is without any additional overhead.
  ///
  /// ⚠️ No need for `Opacity + IgnorePointer` permanent placeholder: that will make the lyrics area
  /// always pressed at the original height, and "full screen" will only become transparent instead
  /// of truly full screen.
  Widget _immersiveChrome(Widget child) {
    if (!_immersive) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: _immersiveChromeVisible ? 1 : 0),
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      builder: (context, v, c) => Opacity(opacity: v, child: c),
      child: AnimatedSize(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        child: _immersiveChromeVisible
            // The UI is not grabbed while the user is operating the control: any pointer activity in the control area (clicking buttons, dragging progress
            // ) will delay automatic folding until 1 second later. Listener only observes the pointer and does not participate in gestures
            // Competition, does not affect the button/drag itself.
            ? Listener(
                onPointerDown: (_) => _noteImmersiveInteraction(),
                onPointerMove: (_) => _noteImmersiveInteraction(),
                onPointerUp: (_) => _noteImmersiveInteraction(),
                child: child,
              )
            : const SizedBox.shrink(),
      ),
    );
  }

  Widget _buildNormalScreenLayout(BuildContext context, Color accent, ThemeData theme, bool isDark) {
    return Column(
      children: [
        _immersiveChrome(
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                IconButton(
                  icon: Icon(Broken.arrow_down_2, size: 28),
                  onPressed: () => Navigator.pop(context),
                ),
                Expanded(
                  child: Column(
                    children: [
                      Text(
                        _allSongs.isNotEmpty
                            ? '${_currentIndex + 1} / ${_allSongs.length}'
                            : '1 / 1',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                          color: accent,
                          letterSpacing: 1.0,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _getDisplayAlbum(),
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 15,
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.9),
                        ),
                      ),
                    ],
                  ),
                ),
                Container(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.08),
                  ),
                  child: IconButton(
                    icon: const Icon(Icons.more_horiz_rounded, size: 22),
                    onPressed: _showMoreMenu,
                  ),
                ),
              ],
            ),
          ),
        ),
        Expanded(
          child: FadeTransition(
            opacity: _fadeAnim,
            // Immersive state: Lyrics directly occupy the entire block (no longer nested in SingleChildScrollView + centered
            // Column) - ListView series needs finite height, and unbounded scrolling column will give it
            // unbounded height; the height hanging under Expanded is naturally limited.
            child: _immersive
                ? _buildArtworkOrLyrics(accent, theme, isDark)
                : Column(
                    children: [
                      Expanded(
                        child: SingleChildScrollView(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              _buildArtworkOrLyrics(accent, theme, isDark),
                              _buildSingleLineLyrics(accent, theme, isDark),
                            ],
                          ),
                        ),
                      ),
                      // Song information + waveform + playback control are pinned above the navigation bar: the distance between the three
                      // Evenly (14dp), leaving another 20dp of breathing space at the bottom, not close to the navigation bar.
                      // The immersive state is completely collapsed (see [_immersiveChrome]).
                      _immersiveChrome(
                  Padding(
                    padding: const EdgeInsets.only(bottom: 20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Title/Artist; Sound quality logo merged into right edge of line, perpendicular to file name
                        // Alignment (2026-10-30: Remove invalid collection heart; logo from bottom
                        // Tool row → Love row → Here, no longer push the title down).
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 28),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    // Super long titles scroll leftward (marquee) to avoid ellipsis truncation
                                    MarqueeText(
                                      text: _currentTitle,
                                      textAlign: TextAlign.left,
                                      active: isPlaying,
                                      scrollWhenPaused: true,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w800,
                                        fontSize: 24,
                                        letterSpacing: 0.2,
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      _getDisplayArtist(),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 15,
                                        color: theme.colorScheme.onSurface
                                            .withValues(alpha: 0.6),
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 10),
                              AudioQualityBadge(
                                audioPath: _currentPath,
                                accentColor: accent,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: AudioWaveformWidget(
                            position: position,
                            duration: duration,
                            accentColor: accent,
                            onSeekStart: () => isSeeking = true,
                            onSeekCancel: () => isSeeking = false,
                            onSeek: (d) {
                              isSeeking = false;
                              setState(() => position = d);
                              player.seek(d);
                            },
                          ),
                        ),
                        const SizedBox(height: 14),
                        AudioControlsWidget(
                          isPlaying: isPlaying,
                          onPlayPause: () => player.playOrPause(),
                          onPrevious: _allSongs.length > 1 ? _playPrevious : null,
                          onNext: _allSongs.length > 1 ? _playNext : null,
                          onShowLyrics: _showLyricModeMenu,
                          onShowSleepTimer: _showSleepTimerDialog,
                          onShowEqualizer: _showEqualizerSheet,
                          onShowQueue: () => _showQueueSheet(accent),
                          playbackMode: _playbackMode,
                          onPlaybackModeSelected: _selectPlaybackMode,
                          accentColor: accent,
                          lyricsDisplayMode: _lyricsDisplayMode,
                          audioPath: _currentPath,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildWideScreenLayout(BuildContext context, Color accent, ThemeData theme, bool isDark) {
    return Row(
      children: [
        Expanded(
          flex: 1,
          child: Column(
            children: [
              _immersiveChrome(
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Row(
                    children: [
                      IconButton(
                        icon: Icon(Broken.arrow_down_2, size: 24),
                        onPressed: () => Navigator.pop(context),
                      ),
                      const SizedBox(width: 12),
                      Container(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.08),
                        ),
                        child: IconButton(
                          icon: const Icon(Icons.more_horiz_rounded, size: 20),
                          onPressed: _showMoreMenu,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: FadeTransition(
                  opacity: _fadeAnim,
                  child: Center(
                    child: _buildArtworkOrLyrics(accent, theme, isDark),
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          flex: 1,
          child: Column(
            children: [
              _immersiveChrome(
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Text(
                    _allSongs.isNotEmpty
                        ? '${_currentIndex + 1} / ${_allSongs.length}'
                        : '1 / 1',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                      color: accent,
                      letterSpacing: 1.0,
                    ),
                  ),
                ),
              ),
              Expanded(
                child: FadeTransition(
                  opacity: _fadeAnim,
                  // The horizontal screen has a low viewport (some models have large fonts zoomed in/big bangs + navigation bar will still overflow),
                  // Three layers of insurance: ① right column text scaling clamp ≤1.2; ② pinned block maxHeight =
                  // The total height of the right column, if it exceeds the total height, the entire block will scroll (normal models cannot scroll); ③ Insufficient space
                  // Priority is given to compressing the upper lyrics area, and the playback controls must be fully visible.
                  child: LayoutBuilder(builder: (context, colBox) {
                    return Column(
                      children: [
                        Expanded(
                          child: SingleChildScrollView(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                _buildSingleLineLyrics(accent, theme, isDark),
                              ],
                            ),
                          ),
                        ),
                        _immersiveChrome(
                          ConstrainedBox(
                            constraints:
                                BoxConstraints(maxHeight: colBox.maxHeight),
                            child: MediaQuery.withClampedTextScaling(
                              maxScaleFactor: 1.2,
                              child: SingleChildScrollView(
                                physics: const ClampingScrollPhysics(),
                                child: Padding(
                                  padding: const EdgeInsets.only(bottom: 6),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                              // Title (centered) + singer; sound quality logo merged into right margin of line,
                              // Vertically aligned with file name (2026-10-30: Remove invalid collections
                              // Heart; Logo from bottom tool row → Heart row → here,
                              // Make room for a full row height for the bottom tool row).
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 24,
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.center,
                                        children: [
                                          // Super long titles scroll leftward (marquee) to avoid ellipsis truncation
                                          MarqueeText(
                                            text: _currentTitle,
                                            textAlign: TextAlign.center,
                                            active: isPlaying,
                                            scrollWhenPaused: true,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w800,
                                              fontSize: 18,
                                              letterSpacing: 0.2,
                                            ),
                                          ),
                                          const SizedBox(height: 4),
                                          Text(
                                            _getDisplayArtist(),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            textAlign: TextAlign.center,
                                            style: TextStyle(
                                              fontSize: 13,
                                              color: theme.colorScheme.onSurface
                                                  .withValues(alpha: 0.6),
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    AudioQualityBadge(
                                      audioPath: _currentPath,
                                      accentColor: accent,
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 4),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 24,
                                ),
                                child: AudioWaveformWidget(
                                  position: position,
                                  duration: duration,
                                  accentColor: accent,
                                  compact: true,
                                  onSeekStart: () => isSeeking = true,
                                  onSeekCancel: () => isSeeking = false,
                                  onSeek: (d) {
                                    isSeeking = false;
                                    setState(() => position = d);
                                    player.seek(d);
                                  },
                                ),
                              ),
                              const SizedBox(height: 6),
                              AudioControlsWidget(
                                isPlaying: isPlaying,
                                compact: true,
                                onPlayPause: () => player.playOrPause(),
                                onPrevious: _allSongs.length > 1
                                    ? _playPrevious
                                    : null,
                                onNext: _allSongs.length > 1 ? _playNext : null,
                                onShowLyrics: _showLyricModeMenu,
                                onShowSleepTimer: _showSleepTimerDialog,
                                onShowEqualizer: _showEqualizerSheet,
                                onShowQueue: () => _showQueueSheet(accent),
                                playbackMode: _playbackMode,
                                onPlaybackModeSelected: _selectPlaybackMode,
                                accentColor: accent,
                                lyricsDisplayMode: _lyricsDisplayMode,
                                audioPath: _currentPath,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                      ],
                    );
                  }),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// "Word by word / sentence by sentence" small logo for the search result list: rounded stroke +
/// thin font, colors are distinguished by form (verb by word = accent color, sentence by sentence =
/// neutral gray).
class _LyricTypeTag extends StatelessWidget {
  final String label;
  final bool enhanced;

  const _LyricTypeTag({required this.label, required this.enhanced});

  @override
  Widget build(BuildContext context) {
    final color = enhanced ? Colors.deepPurpleAccent : Colors.white38;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.55), width: 1),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 10,
          fontWeight: FontWeight.w600,
          height: 1.2,
        ),
      ),
    );
  }
}

/// The source logo of the search results (which lyric source the entry comes from; used in auto
/// mode merge lists to differentiate). The color matching follows the existing convention of this
/// dialog result list (white translucent, see subtitle above).
class _LyricSourceTag extends StatelessWidget {
  final String label;

  const _LyricSourceTag({required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Colors.white24, width: 1),
      ),
      child: Text(
        label,
        style: const TextStyle(
          color: Colors.white54,
          fontSize: 10,
          fontWeight: FontWeight.w600,
          height: 1.2,
        ),
      ),
    );
  }
}

