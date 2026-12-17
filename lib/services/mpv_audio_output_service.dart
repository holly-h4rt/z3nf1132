import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import 'webdav_debug_log.dart';

/// Write an mpv property (same signature as `NativePlayer.setProperty`).
typedef MpvPropertySetter = Future<void> Function(String key, String value);

/// Read an mpv property (same signature as `NativePlayer.getProperty`).
typedef MpvPropertyGetter = Future<String> Function(String key);

/// mpv audio output (AO) compatibility modes.
///
/// ## Background (verified point by point in 2026-09 while investigating RootlessJamesDSP declaring "incompatible")
///
/// The old implementation had only a boolean switch meaning "enable the OpenSL ES output stream", based on the assumption that
/// **mpv uses AudioTrack by default and only switches to OpenSL ES when the switch is on**. That assumption was **wrong**:
///
/// * On a **physical Android device**, media_kit (`NativePlayer` initialization, real.dart) by default
///   writes `ao` as the **single value** `opensles`:
///   `if (isPhysicalDevice || APILevel > 25) 'ao': 'opensles'`.
///   => With the old switch **on or off, the effective AO was exactly the same**; turning it on only added an
///   `audiotrack` fallback candidate. The switch name did not match reality and could not explain RJ's behavior.
/// * RJ (rootless)'s detection mechanism (source `RootlessSessionDatabase.createSession`):
///   for every session found in `dumpsys media.audio_flinger`, it attaches a **silent
///   AudioEffect** (`DynamicsProcessing`, falling back to the hidden `Volume` effect on failure),
///   and **if it cannot attach, it calls `onAppProblemDetected(uid)` -> shows "incompatible" + `stopSelf()`**,
///   which is exactly the screen the user captured. RJ's official documentation attributes this class of failure to
///   "HW-accelerated audio playback (**fast tracks**)".
/// * Differences between the two paths in the mpv source:
///   - `ao_audiotrack`: does **not** request low latency (no `PERFORMANCE_MODE_LOW_LATENCY`,
///     no `FLAG_LOW_LATENCY`), uses a fixed buffer of `getMinBufferSize*2` clamped to
///     75-150 ms, and AudioAttributes = `USAGE_MEDIA` (+`CONTENT_TYPE_MUSIC/MOVIE`)
///     => a normal mixer track that **can theoretically host effects** (RJ can take it over);
///   - `ao_opensles`: libOpenSLES creates its own AudioTrack, and whether it lands in the fast path is decided by the system
///     - exactly the category RJ cites with "some Unity games".
///
/// => The combination that had **never actually been verified** was "put `audiotrack` **first** in the chain":
/// media_kit defaults to the single value opensles, and we had previously only put opensles first.
///
/// ## 2026-09-23 per-mode testing on a physical device (final conclusions)
///
/// | Mode | Physical-device `current-ao` | Session id adopted | Audio-effect app (RJ) |
/// |---|---|---|---|
/// | `audiotrack` first ([MpvAoMode.auto] / [MpvAoMode.audioTrack16]) | `audiotrack` | [OK] | [OK] takeover succeeds, effects audible |
/// | `opensles` first ([MpvAoMode.openSlEs]) | `opensles` | [X] discarded by mpv | [X] still shows "incompatible" |
///
/// Key mechanism: `ao_opensles` **does not understand** `audiotrack-session-id`; the AudioTrack it creates
/// gets a session id assigned separately by the system => we have **no way to broadcast** "which session this app is playing on"
/// (proven by the log `skip OPEN: current-ao="opensles"`) => effect apps can only guess, and when they cannot, they declare
/// "unsupported". This is a protocol-level dead end, not a parameter problem:
/// **the opensles mode cannot coexist with audio-effect apps**.
/// => The default mode must never be opensles; see [MpvAoMode.auto].
///
/// ## Design constraints
///
/// * All native-call failures are swallowed and only logged - **diagnostics must never prevent audio from playing**;
/// * Diagnostics are produced only when [WebdavDebugLog.aoDiagnostics] is enabled (subscriptions are skipped entirely, zero runtime cost);
/// * [configureBeforeOpen] **must** be called before `player.open()`: mpv reads these options only when initializing
///   the AO, so setting them after playback starts is one AudioTrack too late.
enum MpvAoMode {
  /// **Recommended default mode**: `audiotrack` first (falling back to `opensles`) + a fixed audio session id
  /// + broadcasting the "audio effect control session".
  ///
  /// [!] This mode **used to** mean "do not override `ao` at all; use media_kit's default", but
  /// media_kit's default on physical Android devices is the **single value `opensles`** - which sent default
  /// users straight into the "audio-effect app declares incompatible" pit (physical-device log `current-ao="opensles"`
  /// + `skip OPEN`). "Do nothing" is **not a safe default** in this project; both of its consequences
  /// have been measured: the session id is assigned by the system => no way to broadcast; a single-value candidate chain cannot be built => no fallback, just silence.
  ///
  /// It is now equivalent to the former `AudioTrack` mode (the separate `audiotrack` mode from v2.1.5 has been merged in;
  /// see [fromKey]). Why choose it: `ao_audiotrack` does not request low latency, uses normal 75-150 ms
  /// buffering and USAGE_MEDIA, and is the **only** path that root-free audio-effect apps can take over.
  auto('auto'),

  /// Same as [auto], but changes the sample format fed to AudioTrack from float32 to 16-bit PCM
  /// (`audiotrack-pcm-float=no`) - used to rule out abnormal float output on certain devices.
  ///
  /// [!] **The implementation must be a separate property**; never write it as `--ao=audiotrack:pcm-float=no`:
  /// since **0.23.0**, mpv has removed the "driver:sub-option" syntax for `--vo/--ao`
  /// (verbatim from `options/m_option.c` `m_obj_parse_sub_config()`:
  /// *"Sub-options for --vo and --ao were removed from mpv in release 0.23.0."*,
  /// a hit returns `M_OPT_INVALID`) - so that syntax causes **the entire `ao` value to be rejected**,
  /// and media_kit **silently swallows** the write failure (no exception is thrown).
  /// Physical-device symptom: the mode is saved and the log is written, but `requested-ao` still reads back the old value,
  /// so it never took effect (the 2026-09-23 log `mode=audiotrack16 requested-ao="opensles"`
  /// is exactly this symptom; see the post-write read-back checks in [extraOptions] and [applyAudioOutputConfig]).
  ///
  /// Note: after checking `ao_audiotrack.c`, its buffer window is computed from `bps * channels` and clamped to
  /// 75-150 ms; 16-bit and float32 yield the **same frame count**, so this mode and [auto] do not differ in
  /// "whether it is a low-latency/fast track"; the only difference is the bit depth fed to AudioTrack.
  audioTrack16('audiotrack16'),

  /// `opensles` first, audiotrack fallback (= the semantics of the old "OpenSL ES output stream" switch).
  ///
  /// [!] **This mode cannot coexist with audio-effect apps** (measured on a physical device, 2026-09-23): `ao_opensles`
  /// creates its own AudioTrack and does not understand `audiotrack-session-id` => the session id is assigned by the system =>
  /// we have no way to broadcast OPEN => apps such as RootlessJamesDSP still show "incompatible".
  /// It is kept only for the fallback case where "audiotrack cannot be created on certain devices" (in that case the chain
  /// automatically falls back to audiotrack and broadcasts normally). **Do not** treat it as a recommended mode.
  openSlEs('opensles');

  const MpvAoMode(this.key);

  /// Stable key used for persistence (**do not change**; changing it loses user settings).
  final String key;

  /// User-facing technical label. `OpenSL ES` / `AudioTrack` are product/technology names,
  /// which are not translated in any language, so this line is **deliberately not in l10n**.
  ///
  /// The actual driver is shown after `Auto` (`audiotrack` first) - otherwise users cannot tell from the mode name
  /// "which path Auto actually takes", which was exactly the scene of this bug (the name says Auto,
  /// but it actually used opensles, so audio-effect apps judged us incompatible).
  String get label => switch (this) {
        MpvAoMode.auto => 'Auto (AudioTrack)',
        MpvAoMode.audioTrack16 => 'AudioTrack 16-bit',
        MpvAoMode.openSlEs => 'OpenSL ES',
      };

  /// The `ao` candidate chain written to mpv.
  ///
  /// [!] Every chain **must** keep a second candidate: `--ao` is a candidate list (the next one is tried only if the previous cannot be created),
  /// so writing a single value deletes the other from the candidates entirely - when creation fails, mpv
  /// **does not fall back and simply goes silent**, and "silence" is indistinguishable from "the switch did nothing",
  /// which is exactly why this bug went undiagnosed for so long.
  ///
  /// [!] This property is **non-empty**: no mode allows "not writing `ao`" - not writing it keeps media_kit's
  /// physical-device default of the **single value `opensles`**, which is the combination of the two pits above (see the comment on [auto]).
  String get aoChain => switch (this) {
        MpvAoMode.auto => 'audiotrack,opensles',
        // [!] **Only driver names go here**: the `--ao=driver:sub-option=value` syntax has been removed since mpv 0.23.0,
        // and including `:` causes the entire ao value to be rejected (silent failure). Sub-options go through [extraOptions].
        MpvAoMode.audioTrack16 => 'audiotrack,opensles',
        MpvAoMode.openSlEs => 'opensles,audiotrack',
      };

  /// **Additional AO options** required by the mode, written as mpv global options in the form `<prefix>-<option>`
  /// (`options_prefix = "audiotrack"` for `ao_audiotrack`).
  ///
  /// Why `--ao=audiotrack:pcm-float=no` cannot be used: see the comment on [audioTrack16].
  /// These keys must also go through `setProperty` + a **post-write read-back** check; otherwise "written but not applied"
  /// leaves no trace (the media_kit exception-swallowing pit).
  ///
  /// [!] [auto] **explicitly writes `yes`** (= the mpv default) instead of "not writing": mpv options are
  /// **left over within the same instance**, so switching from [audioTrack16] back to [auto] without writing anything
  /// would silently leave the bit depth at 16-bit ("switched modes but behavior did not change" is a pit this project has hit repeatedly).
  /// [openSlEs] writes nothing: it uses the opensles driver, and this option only matters for `ao_audiotrack`.
  List<MapEntry<String, String>> get extraOptions => switch (this) {
        MpvAoMode.auto => const [
            MapEntry<String, String>('audiotrack-pcm-float', 'yes'),
          ],
        MpvAoMode.audioTrack16 => const [
            MapEntry<String, String>('audiotrack-pcm-float', 'no'),
          ],
        MpvAoMode.openSlEs => const <MapEntry<String, String>>[],
      };

  /// Whether this mode needs a fixed audio session id (`audiotrack-session-id` is understood only by `ao_audiotrack`;
  /// `ao_opensles` ignores it).
  ///
  /// The criterion is **whether the candidate chain contains audiotrack**, not "whether the current driver is audiotrack":
  /// even if opensles is first ([openSlEs]), once it cannot be created the chain falls back to audiotrack,
  /// and the fixed session id is still valid and **OPEN can still be broadcast** ([shouldAnnounceOpen]
  /// decides whether to actually announce after reading back `current-ao`). Conversely, when the chain has no audiotrack,
  /// requesting a session id from the system is a pure waste.
  bool get usesSessionId => aoChain.contains('audiotrack');

  /// Restore a mode from its persisted key.
  ///
  /// [!] The **legacy key `audiotrack`** (a separate mode in v2.1.5) has been **merged** into [auto]
  /// (their behavior is byte-for-byte identical: chain `audiotrack,opensles` + fixed session id + session broadcast),
  /// so it is not in [values] and falls through [orElse] to [auto] - existing user settings do not jump.
  static MpvAoMode fromKey(String? key) =>
      values.firstWhere((m) => m.key == key, orElse: () => MpvAoMode.auto);
}

/// mpv audio output (AO) configuration + diagnostics.
class MpvAudioOutputService {
  MpvAudioOutputService._();

  /// Corresponds to the `com.n1g31.z3nf113/audio_session` channel in MainActivity.
  static const MethodChannel _sessionChannel =
      MethodChannel('com.n1g31.z3nf113/audio_session');

  /// The audio session id most recently fixed for a [Player].
  ///
  /// The post-start self-check must use the **same** session id to reproduce RJ's "attach a silent effect" action,
  /// otherwise it would test a different track than the one RJ sees. `Expando` holds no strong reference,
  /// so the entry becomes invalid automatically after the Player is released.
  static final Expando<int> _sessionIdOf = Expando<int>('z3nf113.aoSessionId');

  /// [Player]s that already have mpv log dumping attached (attach once per instance to avoid repeated disk writes).
  static final Expando<bool> _logAttached = Expando<bool>('z3nf113.mpvLogAttached');

  /// [Player]s that have already completed one sampling round (both the `playing` event and the timed fallback may fire;
  /// this deduplicates so each instance writes only one data set).
  static final Expando<bool> _diagnosed = Expando<bool>('z3nf113.aoDiagnosed');

  /// Cache of the APK fingerprint (`versionName @ lastUpdateTime`). The first read goes through the native channel once,
  /// then it is reused - so every playback log can include it at near-zero cost.
  static String? _apkStamp;

  /// [Player]s that already have the "audio effect control session broadcaster" attached (attach once per instance).
  static final Expando<bool> _fxNotifier = Expando<bool>('z3nf113.fxSessionNotifier');

  /// The last playback state **broadcast out**. `playing` events fire repeatedly, while OPEN/CLOSE
  /// should each be sent only when the state **flips**; otherwise effect apps repeatedly rebuild the session.
  static final Expando<bool> _fxAnnounced = Expando<bool>('z3nf113.fxSessionAnnounced');

  /// [Player]s that the caller has declared **abandoned**: no delayed task may touch them afterward.
  ///
  /// ## Why this is required (root cause of the 2026-09-27 physical-device crash)
  ///
  /// Almost all diagnostics in this service are "**read an mpv property back after N seconds**" - because the AO is
  /// created only once playback starts. These read-backs ([NativePlayer.getProperty]) are **raw native calls**.
  /// During that window, the caller may already have called `player.dispose()`:
  /// * The user leaves the player page (`_disposePlayerAfterEqDetach`);
  /// * Opening/switching videos (the handler's `_retirePlayer` retires the previous player);
  /// * **"black-screen automatic software-decode fallback"** - 5 seconds after playback starts, `_switchHwdec` destroys the old player,
  ///   which **collides head-on** with the diagnostic's 3 s / 8 s windows and is a high-frequency path for native crashes in this project.
  ///
  /// Once the mpv ctx is released, a subsequent `getProperty` is a use-after-free => SIGSEGV =>
  /// `CRASH_NATIVE` (a native segfault; the Dart side gets no stack, and the crash report only says
  /// "the system provided no trace"). **`try/catch` cannot catch a native segfault** - the only effective
  /// defense is to check this registry **before** issuing a native call.
  ///
  /// Lifecycle: the caller calls [abandon] **before** destroying the player; entries are stored in an `Expando`
  /// (which holds no strong reference and disappears automatically after the player is GC'd, so it cannot leak).
  static final Expando<bool> _abandoned = Expando<bool>('z3nf113.aoAbandoned');

  /// **Approximate** count of live players: call [notePlayerCreated] after each `Player()` construction;
  /// every destruction point (each of which calls [abandon] first) automatically decrements it.
  ///
  /// ## Why it is needed (2026-09-28 physical-device crash scene)
  ///
  /// Problems like "it crashes after repeatedly entering and leaving the video player page" must answer one number: **how many mpv instances are alive at once**.
  /// `[ledger] live=N` in the log is the only direct evidence - a background session is monopolized, and media_kit's
  /// `dispose()` waits 5 s before `mpv_terminate_destroy`, so N rises monotonically with the number of entries/exits,
  /// and the crash point falls at N>=3.
  static int _livePlayers = 0;

  /// Record one `Player()` construction (**new creation points must be hooked in too**, otherwise the count is too low).
  static void notePlayerCreated(Player player, String where) {
    _livePlayers++;
    WebdavDebugLog.log(
      '[ledger] create($where, #${identityHashCode(player)}) -> live=$_livePlayers',
    );
  }

  /// Declare [player] abandoned (**must be called before `player.dispose()`**).
  ///
  /// There are only 5 `Player.dispose()` sites in the whole codebase, and all are hooked in; new destruction points **must be hooked in too**,
  /// otherwise delayed diagnostics on that path become dangling native calls again.
  static void abandon(Player player) {
    // Decrement the ledger (idempotent: abandoning the same player repeatedly does not double-count).
    if (_abandoned[player] != true) {
      _livePlayers--;
      WebdavDebugLog.log(
        '[ledger] abandon(#${identityHashCode(player)}) -> live=$_livePlayers',
      );
    }
    _abandoned[player] = true;
  }

  /// Whether [player] has been declared abandoned (check this before running any delayed task).
  static bool isAbandoned(Player player) => _abandoned[player] == true;

  /// Complete AO-related configuration **before** `player.open()`.
  ///
  /// [tag] is used only to distinguish callers in logs (`audio` / `video` / `video-switch`).
  /// Returns the fixed session id (null when not fixed), for [schedulePlaybackDiagnostics]
  /// to reuse; the caller does not need to store it.
  static Future<int?> configureBeforeOpen(
    Player player, {
    required MpvAoMode mode,
    required String tag,
  }) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return null;

    // Fix the session id whenever the candidate chain contains audiotrack ([MpvAoMode.usesSessionId]):
    // that is the only credential for announcing "which session this app is playing on".
    final sessionId = mode.usesSessionId ? await _generateAudioSessionId() : null;

    await applyAudioOutputConfig(
      setProperty: platform.setProperty,
      getProperty: platform.getProperty,
      mode: mode,
      sessionId: sessionId,
      tag: tag,
    );

    if (sessionId != null) _sessionIdOf[player] = sessionId;
    // Audio-effect control-session broadcast (Android's official protocol) - attach the listener when playback starts. This is not diagnostics;
    // it is a **feature**: without it, the system equalizer and root-free audio-effect apps do not know our session.
    attachEffectSessionNotifier(player, isVideo: tag.startsWith('video'), tag: tag);
    return sessionId;
  }

  /// Hot-apply a mode to a player that **already has audio output established**.
  ///
  /// mpv's `ao` is a **runtime-writable** property: writing it rebuilds the audio output (possibly with a very brief silence).
  ///
  /// Why this entry point is required: previously the mode **took effect only before `open`**
  /// ([configureBeforeOpen]), so "switching modes during playback" never had any effect -
  /// and AO is an **output path, not sound quality**; the only difference users can observe is "did the sound
  /// change", which feels exactly like "this feature is broken". Verbatim physical-device feedback (2026-09-23):
  /// "I switched through 4 modes and nothing changed".
  ///
  /// Another scenario where it must be called: when **reusing an existing player** (the audio player's
  /// `existingPlayer` / background player branches) no new Player is created, so it does not go through
  /// [configureBeforeOpen] - those two paths previously did not apply the mode at all either.
  static Future<void> applyToRunningPlayer(
    Player player, {
    required MpvAoMode mode,
    required String tag,
  }) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;

    final before = await _tryGetProperty(player, 'current-ao');
    final sessionId = mode.usesSessionId ? await _generateAudioSessionId() : null;

    await applyAudioOutputConfig(
      setProperty: platform.setProperty,
      getProperty: platform.getProperty,
      mode: mode,
      sessionId: sessionId,
      tag: tag,
    );

    if (sessionId != null) _sessionIdOf[player] = sessionId;
    attachEffectSessionNotifier(player, isVideo: tag.startsWith('video'), tag: tag);
    _reannounceIfPlaying(player, isVideo: tag.startsWith('video'), tag: tag);
    _verifyHotSwitch(player, tag: tag, mode: mode, before: before);
  }

  /// Read back `current-ao` after a hot switch - the **only objective basis** for deciding "whether the mode actually took effect"
  /// (you cannot hear the difference; see the comment on [applyToRunningPlayer]).
  static void _verifyHotSwitch(
    Player player, {
    required String tag,
    required MpvAoMode mode,
    required String before,
  }) {
    Future<void>.delayed(const Duration(milliseconds: 900), () async {
      // Within 900 ms the player may already be destroyed (leaving the player page / switching decoders) => check the abandon registry first
      if (isAbandoned(player)) return;
      try {
        final after = await _tryGetProperty(player, 'current-ao');
        final same = before == after;
        WebdavDebugLog.log(
          '[AO/$tag] hot-switch mode=${mode.key} chain="${mode.aoChain}" '
          'current-ao: "$before" -> "$after"${same ? '(unchanged: this mode is equivalent to the current driver, or mpv ignored the hot switch)' : ''}',
        );
      } catch (_) {
        // Diagnostics must never affect playback
      }
    });
  }

  /// Testable core of [configureBeforeOpen]: native calls are injected as callbacks, making it easy to cover
  /// branches such as "each mode's chain", "session present or not", and "property write failure" in unit tests.
  ///
  /// Before `open` and during hot switching use the **same** path: every mode explicitly
  /// writes `ao` ([MpvAoMode.aoChain] is non-empty); there is no "do not override" state - for the reason, see
  /// the comment on [MpvAoMode.auto] (not overriding = falling to media_kit's physical-device default single value opensles).
  @visibleForTesting
  static Future<void> applyAudioOutputConfig({
    required MpvPropertySetter setProperty,
    required MpvPropertyGetter getProperty,
    required MpvAoMode mode,
    required int? sessionId,
    required String tag,
  }) async {
    WebdavDebugLog.log(
      '[AO/$tag] mode=${mode.key} intent: ao="${mode.aoChain}" '
      'sessionId=${sessionId ?? "-"}',
    );

    // 1. AO candidate chain.
    await setAndVerify(
      setProperty: setProperty,
      getProperty: getProperty,
      key: 'ao',
      value: mode.aoChain,
      tag: tag,
    );

    // 2. Fixed audio session: both 0 and null mean "no usable session id", so skip it
    //    (setting 0 is equivalent to letting the system assign one, i.e. the same as not setting it).
    if (sessionId != null && sessionId != 0) {
      await setAndVerify(
        setProperty: setProperty,
        getProperty: getProperty,
        key: 'audiotrack-session-id',
        value: sessionId.toString(),
        tag: tag,
      );
    }

    // 3. Mode-specific extra options (such as 16-bit PCM). These also require a read-back check; see [setAndVerify].
    for (final option in mode.extraOptions) {
      await setAndVerify(
        setProperty: setProperty,
        getProperty: getProperty,
        key: option.key,
        value: option.value,
        tag: tag,
      );
    }
  }

  /// Write an mpv option **and verify it by reading back** - the most important discipline in this project when investigating AO issues.
  ///
  /// Why writing without checking is not enough: **media_kit silently swallows mpv write failures**. When mpv rejects an invalid value, it
  /// only returns an error code (for example, `--ao=driver:sub-option=value` has been invalid since mpv 0.23.0 -> it returns
  /// `M_OPT_INVALID`), and media_kit does not throw, so "written but not a single character took effect" leaves
  /// no trace on the app side. The physical-device symptom was exactly the 2026-09-23 round: the mode was saved, the log was written
  /// (`mode=audiotrack16 requested-ao="opensles"`), but the actual AO did not change at all.
  ///
  /// Returns whether it is confirmed effective (returns false when read-back is impossible, explicitly marked "cannot determine").
  @visibleForTesting
  static Future<bool> setAndVerify({
    required MpvPropertySetter setProperty,
    required MpvPropertyGetter getProperty,
    required String key,
    required String value,
    required String tag,
  }) async {
    try {
      await setProperty(key, value);
    } catch (e) {
      WebdavDebugLog.log('[AO/$tag] set $key="$value" threw: $e');
      return false;
    }
    try {
      final got = await getProperty(key);
      if (got == '?') {
        WebdavDebugLog.log(
          '[AO/$tag] set $key="$value" was written, but the option **cannot be read back**'
          ' (option does not exist / not compiled into this build -> this setting has no effect)',
        );
        return false;
      }
      final ok = got.contains(value);
      final verdict = ok
          ? '[OK] effective'
          : '[X] not effective (mpv rejected this value - invalid syntax/option does not exist; '
              'note that media_kit does not report an error and only silently discards it)';
      WebdavDebugLog.log('[AO/$tag] set $key="$value" read-back="$got" $verdict');
      return ok;
    } catch (e) {
      WebdavDebugLog.log('[AO/$tag] set $key="$value" was written, read-back failed: $e (cannot determine)');
      return false;
    }
  }

  /// Collect audio-output diagnostics once after playback starts (works only when [WebdavDebugLog.aoDiagnostics] is enabled;
  /// the forensics switch [WebdavDebugLog.enabled] **no longer** enables this diagnostic).
  ///
  /// Collect three things, all required:
  /// 1. `current-ao` - the driver mpv **actually resolved at runtime** (`ao` is only an echo of the
  ///    candidate list; reading it is self-deception, and the previous version fell into exactly that trap);
  /// 2. mpv's own log lines (`[cplayer] AO: [xxx]`, `[ao] ... failed ...`) -
  ///    the only source of the reason when the AO cannot be created;
  /// 3. **Native reproduction self-check**: attach `DynamicsProcessing` to the same session id (RJ's detection
  ///    action), directly predicting "will RJ judge us incompatible?".
  static void schedulePlaybackDiagnostics(Player player, String tag) {
    // [!] Subscribe only when both switches are on: enabling only enabled (crash capture) no longer incidentally installs that 11-second
    // raw-native dangling window; enabling only aoDiagnostics leaves the diagnostic with no log to inspect, i.e. a window installed for nothing.
    if (!WebdavDebugLog.enabled || !WebdavDebugLog.aoDiagnostics) return;
    _attachMpvLog(player, tag);

    // [!] Unconditional sentinel: proves this code **was actually executed**.
    // The previous physical-device test log did not contain a single AO line, and at the time we could not distinguish "the call site was never reached"
    // from "it was reached but the event never fired" -> a wasted build. This line separates the two at a glance.
    WebdavDebugLog.log('[AO/$tag] diagnostics armed (playing=${player.state.playing})');
    // Also add a **package fingerprint** line. Reason: `[boot]` is written only once at process start, and in measured logs
    // it is often missing (to get a clean log, users first delete the log file, and the new file then starts
    // partway through). Then "which build is actually running on the phone" becomes unclear again, and another
    // build is needed to confirm it. Attaching the fingerprint to every playback lets even a log that starts midway prove itself.
    unawaited(_logApkStamp(tag));

    // 1. Event-triggered (sampling at the instant playback starts is most accurate).
    try {
      if (player.state.playing) {
        _runDiagnostics(player, tag);
        return;
      }
      late StreamSubscription<bool> sub;
      sub = player.stream.playing.listen((playing) {
        if (!playing) return;
        sub.cancel();
        // The player may already have been replaced/destroyed (the page switched players but the event arrived late) => discard
        if (isAbandoned(player)) return;
        _runDiagnostics(player, tag);
      });
    } catch (_) {
      // Diagnostics must never affect playback
    }

    // 2. Timed fallback: the `playing` event may not arrive (when reusing an existing player it may already be true
    //    and no longer re-emitted, remote streams start slowly, the user did not actually play, etc.); sample unconditionally after 8 s.
    //    Without this layer, "there is nothing in the log" would forever remain an unresolved question.
    // [!] 8 seconds is enough for the user to leave the player page / for the "black-screen automatic software-decode fallback" to replace the player,
    //    so [isAbandoned] must be checked once more at this point (`_runDiagnostics` checks again internally).
    Future<void>.delayed(const Duration(seconds: 8), () {
      if (isAbandoned(player)) return;
      _runDiagnostics(player, tag);
    });
  }

  /// Copy mpv's own logs (AO-related) into the on-disk log.
  ///
  /// This is the only direct evidence for "which candidate in the chain was actually created, and why the others were not":
  /// mpv prints `AO: [<driver>] ...`, and on failure prints something like `Failed to initialize
  /// audio driver '<name>'`, whereas `getProperty('ao')` only echoes the candidate list.
  static void _attachMpvLog(Player player, String tag) {
    if (_logAttached[player] == true) return;
    _logAttached[player] = true;
    try {
      player.stream.log.listen((e) {
        try {
          final text = e.text;
          final lower = text.toLowerCase();
          final prefix = e.prefix.toLowerCase();
          final keep = lower.contains('opensles') ||
              lower.contains('audiotrack') ||
              text.contains('AO:') ||
              (lower.contains('audio') &&
                  (prefix == 'ao' ||
                      prefix.startsWith('ao/') ||
                      prefix.startsWith('cplayer')));
          if (!keep) return;
          WebdavDebugLog.log('[mpv/$tag][${e.prefix}] ${e.text}');
        } catch (_) {
          // A single log-line failure does not affect playback
        }
      });
    } catch (_) {
      // Diagnostics must never affect playback
    }
  }

  /// Append an APK fingerprint line (version @ install time) to the log, so a log that **starts midway** can prove
  /// "which build is actually running on the phone". The fingerprint goes through the native channel once on first read and is cached.
  static Future<void> _logApkStamp(String tag) async {
    try {
      _apkStamp ??= await buildStamp();
      WebdavDebugLog.log('[AO/$tag] apk=${_apkStamp}');
    } catch (_) {
      // Diagnostics must never affect playback
    }
  }

  /// Attach the "audio effect control session" broadcaster: playback start -> OPEN, stop -> CLOSE.
  ///
  /// ## Why it is required (conclusion after tracing RootlessJamesDSP to the source level on 2026-09-23)
  ///
  /// Android's audio-effect control protocol requires **the player itself** to broadcast
  /// `AudioEffect.ACTION_OPEN_AUDIO_EFFECT_CONTROL_SESSION` (with session id + package name +
  /// content type), so effect apps (the system equalizer, root-free audio-effect software) know "which session this app's
  /// audio is on" and can attach effects per session.
  ///
  /// This app had **never** broadcast it before - this is exactly the **protocol-level difference** behind "on the same machine, RJ can process Poweramp
  /// but names Z3nF113 as unsupported": RJ's `SessionReceiver` registers these two actions in its manifest,
  /// and VLC / YouTube Music / Poweramp all implement it.
  ///
  /// Only meaningful for modes with a **fixed session id**: the session id comes from `audiotrack-session-id`,
  /// used by mpv's `ao_audiotrack`. With `opensles` (the [MpvAoMode.openSlEs] mode,
  /// or when [MpvAoMode.auto] falls back to opensles), the session id is assigned by the system, so we cannot know it
  /// and therefore cannot announce it - [shouldAnnounceOpen] blocks this broadcast in that case.
  ///
  /// [!] Never throw: a broadcast failure **must never** affect playback.
  static void attachEffectSessionNotifier(
    Player player, {
    required bool isVideo,
    required String tag,
  }) {
    if (_fxNotifier[player] == true) return;
    _fxNotifier[player] = true;
    try {
      player.stream.playing.listen((playing) {
        // The player may already be destroyed (this listener is bound to its stream, and events may arrive late)
        if (isAbandoned(player)) return;
        final last = _fxAnnounced[player];
        if (last == playing) return; // only react to state flips
        // If OPEN was never announced, there is no need to send CLOSE (avoid closing a session nobody knows about).
        if (!playing && last != true) return;
        _fxAnnounced[player] = playing;
        unawaited(_announceEffectSession(
          player,
          open: playing,
          isVideo: isVideo,
          tag: tag,
        ));
      });
    } catch (_) {
      // A broadcast failure never affects playback
    }
  }

  /// **Re-announce once** after the session id changes.
  ///
  /// Why re-announcing is required: switching modes during playback obtains a new session id, and `playing` **does not** re-fire
  /// just because the session id changed (it stays true) => relying only on [attachEffectSessionNotifier]'s
  /// listener would leave effect apps stuck on the **old session**, manifesting as "switching modes makes the effects disappear".
  static void _reannounceIfPlaying(
    Player player, {
    required bool isVideo,
    required String tag,
  }) {
    try {
      if (isAbandoned(player)) return;
      if (!player.state.playing) return;
      _fxAnnounced[player] = true;
      unawaited(_announceEffectSession(
        player,
        open: true,
        isVideo: isVideo,
        tag: tag,
      ));
    } catch (_) {
      // A broadcast failure never affects playback
    }
  }

  /// The actual broadcast action (before OPEN, confirm that mpv really created the AudioTrack on our fixed session id).
  static Future<void> _announceEffectSession(
    Player player, {
    required bool open,
    required bool isVideo,
    required String tag,
  }) async {
    try {
      // This method **spans multiple awaits** (including 1 s x 3 retries below), and the player may be disposed at any point
      if (isAbandoned(player)) return;
      final sid = _sessionIdOf[player];
      if (sid == null || sid == 0) return; // session id assigned by the system -> cannot announce
      final platform = player.platform;
      if (platform is! NativePlayer) return;
      if (open) {
        // [!] Only when `current-ao` really lands on audiotrack is this session id the one **that audio actually
        // flows through**. Otherwise effect apps would attach to an empty session - the state of "attached but no audio
        // flowing through" would be judged by RJ as "lost routing control" and trigger a popup.
        //
        // The `playing` event may fire before AO initialization (the first frame of a remote stream is slower), so allow a few attempts:
        // otherwise this announcement is silently lost, and it is exactly the starting point of the whole chain.
        var ao = await _tryGetProperty(player, 'current-ao');
        for (var attempt = 0;
            attempt < 3 && !ao.toLowerCase().contains('audiotrack');
            attempt++) {
          await Future<void>.delayed(const Duration(seconds: 1));
          if (isAbandoned(player)) return; // abandoned; stop waiting
          ao = await _tryGetProperty(player, 'current-ao');
        }
        if (!shouldAnnounceOpen(sessionId: sid, currentAo: ao)) {
          WebdavDebugLog.log(
            '[FX/$tag] skip OPEN: current-ao="$ao" (the fixed session id was not adopted by mpv; '
            'ignore this line if you do not want audio-effect apps to take over; to let them take over, switch to "Auto (AudioTrack)" or '
            'the "AudioTrack 16-bit" mode - the OpenSL ES session id is assigned by the system, '
            'so it cannot be announced at the protocol level, and this app can do nothing about it)',
          );
          return;
        }
      }
      final r = await _notifyEffectSessionNative(
        sessionId: sid,
        open: open,
        isVideo: isVideo,
      );
      WebdavDebugLog.log(
        '[FX/$tag] ${open ? "OPEN" : "CLOSE"} session=$sid -> $r',
      );
    } catch (_) {
      // A broadcast failure never affects playback
    }
  }

  /// Decision core of [attachEffectSessionNotifier]: should we announce to the system right now
  /// that "this app is playing on this session".
  ///
  /// Extracted as a **pure function** for regression tests (physical-device behavior cannot be automated). The pinned invariant:
  /// announce only when "there is a session id" and "that session id is actually used by mpv" (`current-ao` lands on audiotrack)
  /// are **both** satisfied - missing either one makes effect apps attach to an empty session,
  /// and that state is judged by RootlessJamesDSP as "lost routing control" and triggers a popup.
  @visibleForTesting
  static bool shouldAnnounceOpen({
    required int? sessionId,
    required String? currentAo,
  }) {
    if (sessionId == null || sessionId == 0) return false;
    return (currentAo ?? '').toLowerCase().contains('audiotrack');
  }

  static Future<String> _notifyEffectSessionNative({
    required int sessionId,
    required bool open,
    required bool isVideo,
  }) async {
    if (!Platform.isAndroid) return 'skip:not-android';
    try {
      final r = await _sessionChannel.invokeMethod<String>(
        'notifyEffectSession',
        <String, dynamic>{
          'sessionId': sessionId,
          'open': open,
          // AudioEffect.CONTENT_TYPE_MUSIC = 2 / CONTENT_TYPE_MOVIE = 4
          'contentType': isVideo ? 4 : 2,
        },
      );
      return r ?? 'null';
    } catch (e) {
      return 'error:$e';
    }
  }

  static void _runDiagnostics(Player player, String tag) {
    // [!] The player is abandoned (the caller is about to/has already disposed it) => do not issue a single native call
    if (isAbandoned(player)) return;
    if (_diagnosed[player] == true) return; // event and timed fallback are either/or; sample only one set
    _diagnosed[player] = true;
    Future<void>(() async {
      try {
        // Wait for the AO to be actually created (the first frame of a remote stream may be slower), then read back after 3 s.
        await Future<void>.delayed(const Duration(seconds: 3));
        // [!] During these 3 seconds the player may well be destroyed - leaving the player page, opening the next video,
        //    or the "black-screen automatic software-decode fallback" (5 s after playback starts, `_switchHwdec` destroys the old player)
        //    all lead to dispose. Reading a property from a released mpv ctx = use-after-free =>
        //    CRASH_NATIVE (no stack on the Dart side). So **re-check after every await**.
        if (isAbandoned(player)) return;
        final platform = player.platform;
        if (platform is! NativePlayer) return;

        final current = await _tryGetProperty(player, 'current-ao');
        final requested = await _tryGetProperty(player, 'ao');
        // `audio-params` = the parameters sent to the AO after decoding; `audio-out-params` = the parameters actually
        // sent to the device (sample rate/channels/format) - the fast path has requirements on all three.
        final params = await _tryGetProperty(player, 'audio-params');
        final outParams = await _tryGetProperty(player, 'audio-out-params');
        WebdavDebugLog.log(
          '[AO/$tag] ACTUAL current-ao="$current" requested-ao="$requested"',
        );
        WebdavDebugLog.log(
          '[AO/$tag] params=$params | out-params=$outParams',
        );

        final sid = _sessionIdOf[player];
        if (sid == null || sid == 0) {
          WebdavDebugLog.log('[AO/$tag] effect-attach probe: skipped (this mode has no fixed session id)');
        } else {
          final verdict = await _probeEffectAttach(sid);
          // [!][!] Semantic boundary (**do not** treat it, as v2 did, as a prediction of "will RJ judge us incompatible"
          // ): this probe attaches an effect to **a session created by this app's own uid** -
          // Android always allows the session owner, so it is necessarily ok; that is a different situation from RJ's.
          // RJ attaches **from its own uid to someone else's session** -> it needs
          // MODIFY_AUDIO_ROUTING-level permission (the Shizuku/root path), which this probe cannot test.
          // It can truly prove only two things:
          //   1. the session id really exists in the audio system and accepts an effect (=> it is not offload/DIRECT);
          //   2. combined with current-ao=audiotrack, it confirms that the "fixed session id" chain really works.
          WebdavDebugLog.log(
            '[AO/$tag] effect-attach probe sid=$sid -> $verdict'
            ' ([!] this uid is necessarily ok on its own session; it **cannot** predict whether RJ can attach across uids)',
          );
        }
        final device = await _describeAudioOutput();
        WebdavDebugLog.log('[AO/$tag] device=$device');
      } catch (e) {
        WebdavDebugLog.log('[AO/$tag] diagnostics failed: $e');
      }
    });
  }

  /// A single property read-back failure (e.g. an older mpv without this property) must not abort the whole diagnostic.
  ///
  /// [!] **It takes a [Player] rather than a [NativePlayer] so it can check [isAbandoned] before issuing native calls**:
  /// almost all call sites of this method are after `Future.delayed`, by which time the player may already be `dispose()`d.
  /// Calling `getProperty` on a released mpv ctx is a use-after-free => `CRASH_NATIVE`,
  /// and `try/catch` **cannot catch** a native segfault - only this explicit check can stop it.
  /// Here `player.platform` is **re-fetched on every call**, with no cached stale reference.
  static Future<String> _tryGetProperty(Player player, String key) async {
    if (isAbandoned(player)) return '?';
    try {
      final platform = player.platform;
      if (platform is! NativePlayer) return '?';
      if (isAbandoned(player)) return '?';
      // Crash-location sentinel: the next line is a **raw native call**. If the process crashes here (native segfault,
      // no stack on the Dart side), this line is the **last line** of webdav_debug.log - without adb it is
      // the only evidence that pins the "crash" to a specific statement.
      WebdavDebugLog.log(
        '[AO] -> getProperty "$key" (#${identityHashCode(player)})',
      );
      return await platform.getProperty(key);
    } catch (_) {
      return '?';
    }
  }

  /// Reproduce RJ's "attach a silent effect" action and return a readable conclusion.
  ///
  /// [!] **Do not** treat it as a prediction of "will RJ judge us incompatible" (v2's diagnostic text said so,
  /// which was wrong): it uses **this app's uid and a session it created itself**, and the owner is always allowed.
  /// Its value is limited to two things:
  /// 1. Prove that the session is genuinely valid - offload/DIRECT output **does not accept effects at all**,
  ///    so being able to attach proves we are not on that path;
  /// 2. Prove that the session id fixed by `audiotrack-session-id` is actually used by mpv.
  /// The native side only creates + immediately releases (no enable, no gain change), so it **never mutes playback**.
  static Future<String> _probeEffectAttach(int sessionId) async {
    if (!Platform.isAndroid) return 'skip:not-android';
    try {
      final r = await _sessionChannel.invokeMethod<String>(
        'probeEffectAttach',
        <String, dynamic>{'sessionId': sessionId},
      );
      return r ?? 'null';
    } catch (e) {
      return 'error:$e';
    }
  }

  /// Device-side audio-output profile (fast-mixer frame count/native sample rate + active playback configuration).
  static Future<String> _describeAudioOutput() async {
    if (!Platform.isAndroid) return 'skip:not-android';
    try {
      final r = await _sessionChannel.invokeMethod<String>('describeAudioOutput');
      return r ?? 'null';
    } catch (e) {
      return 'error:$e';
    }
  }

  /// Package fingerprint: `<versionName>@<lastUpdateTime>` (provided by the native side).
  ///
  /// Purpose: prove "which build is actually running on the phone" during **adb-less** physical-device investigations.
  /// The version number usually does not change between two diagnostic builds (neither is released), so lastUpdateTime **must** be included.
  static Future<String> buildStamp() async {
    if (!Platform.isAndroid) return 'not-android';

    // MissingPluginException retry (2026-11-01): this app uses audio_service's cached
    // engine, and on the cold-start restore path Dart's first channel query may happen before the native handler is registered;
    // registration takes only milliseconds - wait briefly and resend. Retry only this kind of "expected temporary
    // failure"; keep the original semantics for all other exceptions.
    for (var attempt = 0; ; attempt++) {
      try {
        // [!] A timeout is required: this method is `await`ed in `main()` (the `[boot]` sentinel),
        // and it uses a MethodChannel - if the native side does not respond (engine not ready, main thread occupied by
        // player initialization, etc.), this await before `runApp()` will **hang startup**.
        // Diagnostics must never have that power.
        final r = await _sessionChannel
            .invokeMethod<String>('buildStamp')
            .timeout(const Duration(seconds: 3));
        return r ?? '?';
      } on MissingPluginException {
        if (attempt >= 3) return 'error:MissingPluginException';
        await Future<void>.delayed(const Duration(milliseconds: 500));
      } catch (e) {
        return 'error:$e';
      }
    }
  }

  /// Request an audio session id from the system.
  ///
  /// Returns null when unavailable (not Android / channel missing / native exception) -
  /// the caller should silently skip `audiotrack-session-id` and must never interrupt playback because of it.
  static Future<int?> _generateAudioSessionId() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _sessionChannel.invokeMethod<int>('generateAudioSessionId');
    } catch (_) {
      // No native implementation in the test environment (MissingPluginException) is expected; return silently
      return null;
    }
  }
}
