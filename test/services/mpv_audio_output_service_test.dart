import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/mpv_audio_output_service.dart';

/// Regression test: mpv audio output (AO) configuration and compatible gears.
///
/// Background (user feedback RootlessJamesDSP determined that Z3nF113 is "incompatible", reviewed in 2026-09):
/// * media_kit writes `ao` as **single value** `opensles` by default on Android **real devices**
///   （`real.dart`: `if (isPhysicalDevice || APILevel > 25) 'ao': 'opensles'`），
/// So the actual AO is exactly the same when the "OpenSL ES switch" is turned on/off - that switch is a no-op.
/// * `--ao` of mpv is a **candidate list**, a single value is equivalent to deleting the entire other driver; when it cannot be built
/// **No rollback, direct mute**, which is indistinguishable from "switch does not take effect", this is a bug
/// The direct reason for the long-term failure to locate. Therefore "at least two candidates" must be nailed down in the test.
/// * **`--ao=driver:suboption=value` syntax was removed since mpv 0.23.0** (`m_option.c`:
///   *"Sub-options for --vo and --ao were removed from mpv in release 0.23.0."*），
/// Bringing `:` will cause **the entire ao to be rejected**; and media_kit **swallowed silently** failed this time.
/// Real machine symptoms: The gear is saved and the log is entered (`requested-ao` readback is still the old value), but it does not actually take effect.
/// ⇒ Therefore, "`:` must not appear in the ao chain" + "must be read back after writing" are nailed together.
/// * `audiotrack-session-id` / `audiotrack-pcm-float` is `ao_audiotrack`
/// `options_prefix = "audiotrack"` Global option (not ao suboption).
///
/// **2026-09-23 Real machine measured gear by gear** (the gear set in this document is derived from this):
/// * `audiotrack` takes priority → `current-ao="audiotrack"`, the session number is adopted, after broadcasting OPEN
/// The sound effect software works normally and the sound effects are audible;
/// * `opensles` takes precedence → `current-ao="opensles"`, the session number is discarded by mpv (`ao_opensles`
/// Don't know this option) ⇒ Unable to broadcast ⇒ Still pops up "Incompatible".
/// ⇒ The default gear (`auto`) must fall on audiotrack, and **no "ao" is allowed in any gear**.
///
/// Once these invariants are changed back, it will be difficult to see the code with the naked eye
/// (it is just a string), so it is nailed in the test.
void main() {
  /// Simulated mpv option list: whatever is written is read back.
  late Map<String, String> written;

  /// Simulate "does mpv recognize this option" - if it is not in the collection, read back '?' (in
  /// reality, an exception is thrown).
  late Set<String> mpvKnownKeys;

  Future<void> apply({
    required MpvAoMode mode,
    int? sessionId,
  }) {
    return MpvAudioOutputService.applyAudioOutputConfig(
      setProperty: (key, value) async => written[key] = value,
      getProperty: (key) async =>
          mpvKnownKeys.contains(key) ? (written[key] ?? '') : '?',
      mode: mode,
      sessionId: sessionId,
      tag: 'test',
    );
  }

  Future<bool> setVerify({
    required String key,
    required String value,
    bool known = true,
  }) {
    return MpvAudioOutputService.setAndVerify(
      setProperty: (k, v) async => written[k] = v,
      getProperty: (k) async {
        if (!known) return '?';
        return written[k] ?? '';
      },
      key: key,
      value: value,
      tag: 'test',
    );
  }

  setUp(() {
    written = <String, String>{};
    mpvKnownKeys = <String>{
      'ao',
      'audiotrack-session-id',
      'audiotrack-pcm-float',
    };
  });

  group('AO candidate chain', () {
    test('auto (default gear): audiotrack ranks first, opensles takes the bottom', () async {
      await apply(mode: MpvAoMode.auto);
      final chain = written['ao'];
      expect(
        chain,
        isNotNull,
        reason: 'auto must be written **explicitly** ao: not writing it means using the media_kit real machine default'
            'Single value opensles - when tested on a real machine, the sound effect software under this combination must play "incompatible".'
            'Moreover, it does not fall back (mute) when the single value chain cannot be built, which is the root cause of "the default gear is not easy to use".',
      );
      final parts = chain!.split(',');
      expect(
        parts.first.startsWith('audiotrack'),
        isTrue,
        reason: 'The whole point of this setting is to make audiotrack really effective——'
            'Its source code does not require low latency, 75~150ms ordinary buffering, USAGE_MEDIA,'
            'It is the only link that has evidence (and has been verified by real devices) that can be taken over by root-free audio software.',
      );
      expect(parts, contains('opensles'), reason: 'You must keep something in mind to prevent "it will become silent if it cannot be built"');
    });

    test('Each gear must be a "candidate list" and cannot be reduced to a single value.', () {
      for (final mode in MpvAoMode.values) {
        final chain = mode.aoChain;
        expect(
          chain.contains(','),
          isTrue,
          reason: '${mode.key}: --ao of mpv is a candidate list; if a single value fails, there will be no fallback and the sound will be muted directly.',
        );
        expect(chain.split(',').length, greaterThanOrEqualTo(2));
      }
    });

    test('":" must not appear in an ao chain (mpv 0.23 onwards, the sub-option is removed, and the entire ao with it is rejected)', () {
      for (final mode in MpvAoMode.values) {
        final chain = mode.aoChain;
        expect(
          chain.contains(':'),
          isFalse,
          reason: '${mode.key}: "$chain" - `--ao=driver:suboption=value` since mpv 0.23.0'
              'Illegal (M_OPT_INVALID), and media_kit will silently swallow this failure:'
              'It seems that the gear has been saved and the log has been entered, but in fact not a single byte has taken effect (2026-09-23 Real machine log evidence)',
        );
      }
    });

    test('audiotrack 16-bit gear: chain only puts driver name, bit depth goes **independent** global option', () async {
      await apply(mode: MpvAoMode.audioTrack16);
      expect(
        written['ao'],
        'audiotrack,opensles',
        reason: 'Sub-options with `:` will be rejected (silently) by mpv, and only pure driver chains can be written.',
      );
      expect(
        written['audiotrack-pcm-float'],
        'no',
        reason: 'options_prefix = "audiotrack" of ao_audiotrack,'
            'Therefore, the bit depth option name is audiotrack-pcm-float (global option, written independently)',
      );
    });

    test('The bit depth option must be declared explicitly, leaving no "remnants of the last bit"', () async {
      // The options of mpv are residual within the same instance: if you write nothing when switching from 16-bit back to auto,
      // The bit depth will silently stop at 16-bit - another "switched gear but unchanged behavior".
      for (final mode in MpvAoMode.values) {
        written.clear();
        await apply(mode: mode, sessionId: 7);
        final pcm = written['audiotrack-pcm-float'];
        switch (mode) {
          case MpvAoMode.auto:
            expect(pcm, 'yes', reason: 'Explicitly write back the mpv default value and clear out any remaining 16-bit');
          case MpvAoMode.audioTrack16:
            expect(pcm, 'no');
          case MpvAoMode.openSlEs:
            expect(
              pcm,
              isNull,
              reason: '${mode.key}: This gear uses opensles driver.'
                  'audiotrack-pcm-float is only meaningful for ao_audiotrack. If written, it will be noise.',
            );
        }
      }
    });

    test('opensles gear: opensles is at the first position and audiotrack is at the bottom (**Only for the bottom**)', () async {
      await apply(mode: MpvAoMode.openSlEs);
      final parts = written['ao']!.split(',');
      expect(parts.first, 'opensles',
          reason: 'The existence meaning of this file is only "when the audiotrack of individual devices cannot be built, try it in reverse";'
              'Tested on a real machine, it **cannot** be taken over by the sound effect software (the session number is assigned by the system and cannot be broadcast).'
              'So it must not be made into the default or recommended gear.');
      expect(parts, contains('audiotrack'));
    });

    test('The gear key is stable and can go back and forth (changing the key will lose user settings)', () {
      for (final mode in MpvAoMode.values) {
        expect(MpvAoMode.fromKey(mode.key), mode);
        expect(mode.key, isNotEmpty);
        expect(mode.label, isNotEmpty);
      }
      expect(MpvAoMode.fromKey('nonexistent-key'), MpvAoMode.auto);
      expect(MpvAoMode.fromKey(null), MpvAoMode.auto);
    });

    test('The history key audiotrack (has been merged into auto) can still be parsed, and the settings of old users will not jump.', () {
      expect(
        MpvAoMode.fromKey('audiotrack'),
        MpvAoMode.auto,
        reason: 'v2.1.5\'s independent `audiotrack` stall behaves exactly like auto (chain + session number'
            '+ session broadcast), after merging, the old key must fall to auto instead of discarding/reporting an error',
      );
    });

    test('All gears must have a fixed audio session number (audiotrack is included in the candidate chain)', () {
      for (final mode in MpvAoMode.values) {
        expect(
          mode.usesSessionId,
          isTrue,
          reason: '${mode.key}: The session number is the only credential for "declaring the session on which this application will speak";'
              'Even if opensles comes first, it will still be useful once you fall back to audiotrack',
        );
      }
    });
  });

  group('Read back verification after writing (media_kit will silently swallow the write failure of mpv)', () {
    test('readback consistent → true', () async {
      expect(await setVerify(key: 'ao', value: 'audiotrack,opensles'), isTrue);
      expect(written['ao'], 'audiotrack,opensles');
    });

    test('mpv rejects the value (readback is still the old value) → false', () async {
      // Simulate a real failure: mpv receives an illegal value for a legal attribute → returns M_OPT_INVALID,
      // Option **keep old value**; media_kit does not throw exceptions (so it can only be discovered by reading back).
      final ok = await MpvAudioOutputService.setAndVerify(
        setProperty: (k, v) async {}, // Writes are dropped by mpv
        getProperty: (k) async => 'opensles', // Reading back is still the old value
        key: 'ao',
        value: 'audiotrack,opensles',
        tag: 'test',
      );
      expect(ok, isFalse, reason: 'When the readback is not equal to the written value, it must be judged as "not valid"');
    });

    test('The option does not exist in this build (read back "?") → false, and no exception is thrown', () async {
      expect(
        await setVerify(key: 'audiotrack-session-id', value: '123', known: false),
        isFalse,
      );
    });

    test('setProperty itself throws an exception → false and does not throw it out', () async {
      final ok = await MpvAudioOutputService.setAndVerify(
        setProperty: (k, v) async => throw StateError('boom'),
        getProperty: (k) async => '',
        key: 'ao',
        value: 'audiotrack,opensles',
        tag: 'test',
      );
      expect(ok, isFalse);
    });

    test('The entire gear application process: Even if the session number cannot be written, ao still writes it', () async {
      mpvKnownKeys.remove('audiotrack-session-id');
      await apply(mode: MpvAoMode.auto, sessionId: 4242);
      expect(written['ao'], MpvAoMode.auto.aoChain);
      expect(written['audiotrack-session-id'], '4242');
    });
  });

  group('AO writing timing (take the same entrance before opening and hot switching during playback)', () {
    test('auto also explicitly writes ao before open - "no overwriting" is no longer the semantics of any gear', () async {
      // This article is driven by the real machine log on 2026-09-23: the default gear used to "do not write ao",
      // So it falls to media_kit’s default single value opensles (`current-ao="opensles"`),
      // The session number is discarded, `[FX] skip OPEN`, and the sound effect software will inevitably display "incompatible".
      await apply(mode: MpvAoMode.auto);
      expect(
        written.containsKey('ao'),
        isTrue,
        reason: 'The default gear must fall on the audiotrack chain, and the real device default of media_kit cannot be used.',
      );
      expect(written['ao'], MpvAoMode.auto.aoChain);
    });

    test('Repeated application of the same gear (switching gears during simulated playback) is stable and still has a bottom line.', () async {
      for (final mode in MpvAoMode.values) {
        written.clear();
        await apply(mode: mode, sessionId: 99);
        await apply(mode: mode, sessionId: 99);
        expect(written['ao'], mode.aoChain, reason: '${mode.key}: idempotent, and the chain must be protected');
        expect(written['ao']!.contains(','), isTrue);
      }
    });
  });

  group('audio session id', () {
    test('Get the session number: write audiotrack-session-id to fix the session', () async {
      await apply(mode: MpvAoMode.auto, sessionId: 4242);
      expect(written['audiotrack-session-id'], '4242');
    });

    test('The session number is 0: skip (setting 0 means letting the system assign another one, which is the same as not setting it)', () async {
      await apply(mode: MpvAoMode.auto, sessionId: 0);
      expect(written.containsKey('audiotrack-session-id'), isFalse);
    });

    test('The session number is unavailable (null): skipped and does not affect other attributes', () async {
      await apply(mode: MpvAoMode.auto);
      expect(written.containsKey('audiotrack-session-id'), isFalse);
      expect(written['ao'], MpvAoMode.auto.aoChain);
    });
  });

  group('Diagnosis must not affect playback', () {
    test('setProperty all throws exceptions: no external throws, normal returns', () async {
      await expectLater(
        MpvAudioOutputService.applyAudioOutputConfig(
          setProperty: (key, value) async => throw StateError('set boom'),
          getProperty: (key) async => '',
          mode: MpvAoMode.auto,
          sessionId: 1,
          tag: 'test',
        ),
        completes,
      );
    });

    test('getProperty (readback diagnosis) throws an exception: no external throw, and the previous write is not skipped', () async {
      await expectLater(
        MpvAudioOutputService.applyAudioOutputConfig(
          setProperty: (key, value) async => written[key] = value,
          getProperty: (key) async => throw StateError('get boom'),
          mode: MpvAoMode.openSlEs,
          sessionId: 1,
          tag: 'test',
        ),
        completes,
      );
      expect(written['ao'], MpvAoMode.openSlEs.aoChain);
    });
  });

  group('Audio effects control session broadcast (Android official protocol)', () {
    // Background: The root cause of RootlessJamesDSP's "Not Supported" dialog is **This application has never broadcast**
    // `AudioEffect.ACTION_OPEN_AUDIO_EFFECT_CONTROL_SESSION` - The action is given by
    // The player actively sends it out, and RJ's SessionReceiver (manifest registration) receives it to know "this application's
    // Which session the audio is on". VLC / YouTube Music / Poweramp all implement it.
    //
    // The real machine cannot be automated, so the judgment core is extracted into a pure function and nailed here: **Only** the session number is really used
    // Declaration is allowed only when mpv is used (current-ao falls in audiotrack) - otherwise the effect application will hang
    // On an empty session, RJ will judge it as "loss of routing control" and trigger a dialog.
    // Real device log evidence (2026-09-23): The sound effect takes effect after the audiotrack gear OPEN is set;
    // The opensles gear is blocked by this judgment (`skip OPEN`), and the sound effect software still pops up - consistent.

    test('The session number is missing or 0: no announcement (the session number is assigned by the system and cannot be informed)', () {
      expect(
        MpvAudioOutputService.shouldAnnounceOpen(
          sessionId: null,
          currentAo: 'audiotrack',
        ),
        isFalse,
      );
      expect(
        MpvAudioOutputService.shouldAnnounceOpen(
          sessionId: 0,
          currentAo: 'audiotrack',
        ),
        isFalse,
      );
    });

    test('current-ao is not an audiotrack: not announced (to avoid being hung up in a session with no audio streaming)', () {
      for (final ao in <String>['opensles', '?', '', 'aaudio']) {
        expect(
          MpvAudioOutputService.shouldAnnounceOpen(sessionId: 4242, currentAo: ao),
          isFalse,
          reason: '"$ao" When this session number is not the one through which audio is flowing;'
              'Declaring it will cause the effect application to hang the session → RJ judgment "loss of routing control"',
        );
      }
    });

    test('The session number is valid and current-ao=audiotrack: announced (the only correct combination)', () {
      expect(
        MpvAudioOutputService.shouldAnnounceOpen(
          sessionId: 4242,
          currentAo: 'audiotrack',
        ),
        isTrue,
      );
      expect(
        MpvAudioOutputService.shouldAnnounceOpen(
          sessionId: 4242,
          currentAo: 'AudioTrack',
        ),
        isTrue,
        reason: 'The case of the driver name should not affect the determination',
      );
    });
  });
}
