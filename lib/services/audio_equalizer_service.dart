import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

/// Equalizer presets.
enum EqPreset {
  flat,
  vocal, // HD vocals
  bass, // bass
  live, // on site
  jazz, // jazz
}

extension EqPresetExtension on EqPreset {
  /// Localized tags (requires passing in L10n instance).
  String labelL10n(dynamic l10n) {
    switch (this) {
      case EqPreset.flat:
        return l10n.eq_preset_flat;
      case EqPreset.vocal:
        return l10n.eq_preset_vocal;
      case EqPreset.bass:
        return l10n.eq_preset_bass;
      case EqPreset.live:
        return l10n.eq_preset_live;
      case EqPreset.jazz:
        return l10n.eq_preset_jazz;
    }
  }

  String get key {
    switch (this) {
      case EqPreset.flat:
        return 'flat';
      case EqPreset.vocal:
        return 'vocal';
      case EqPreset.bass:
        return 'bass';
      case EqPreset.live:
        return 'live';
      case EqPreset.jazz:
        return 'jazz';
    }
  }

  static EqPreset fromKey(String key) {
    return EqPreset.values.firstWhere(
      (p) => p.key == key,
      orElse: () => EqPreset.flat,
    );
  }

  /// 10-band equalizer gain value (dB, floating point number). mpv default frequency band: 31.25,
  /// 62.5, 125, 250, 500, 1000, 2000, 4000, 8000, 16000 Hz Gain range: -12.0 ~ +12.0 dB
  List<double> get bandGainsDb {
    switch (this) {
      case EqPreset.flat:
        return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
      case EqPreset.vocal: // HD Vocal: Boost mid-frequency 1-4kHz
        return [-2.0, -1.0, 0, 0, 0, 2.0, 5.0, 8.0, 5.0, 3.0];
      case EqPreset.bass: // Bass: Improve the low frequency band (obviously discernible, with peak compression to prevent clipping)
        return [5.0, 7.0, 5.0, 2.0, 0, 0, 0, -1.0, -2.0, -2.0];
      case EqPreset.live: // Live: Flat + slight treble boost
        return [1.0, 0, 0, 0, 0, 0, 1.0, 2.0, 3.0, 3.0];
      case EqPreset.jazz: // Jazz: V-Curve
        return [4.0, 2.0, 0, -1.0, -2.0, -2.0, 0, 3.0, 5.0, 6.0];
    }
  }
}

/// Audio equalizer service: uses the libavfilter equalizer filter wrapped in mpv lavfi.
///
/// mpv itself does not have a built-in equalizer filter and needs to call libavfilter's equalizer
/// through the lavfi wrapper. Format:
/// lavfi=[equalizer=f=<freq>:g=<gain>,equalizer=f=<freq>:g=<gain>,...] Append acompressor to the
/// end of the bass preset for peak compression (anti-clipping, no change in loudness); the
/// remaining presets maintain pure links to preserve listening differences. The unit of gain is dB
/// (floating point number), for example, 5.0 = 5 dB, range -12.0 ~ +12.0 dB
class AudioEqualizerService {
  /// Currently associated mpv native player
  NativePlayer? _nativePlayer;

  /// Current default
  EqPreset _currentPreset = EqPreset.flat;

  /// Is the equalizer enabled?
  bool _isEnabled = false;
  bool get isEnabled => _isEnabled;

  /// Initialize the equalizer (requires NativePlayer reference).
  Future<void> attach(NativePlayer player) async {
    _nativePlayer = player;
    _isEnabled = true;
    // Apply current preset (restore last used)
    await applyPreset(_currentPreset);
  }

  /// Release the EQ (clear the filter).
  ///
  /// ⚠️ Two constraints that must be adhered to, otherwise native will crash (the Dart side cannot get any stack):
  /// 1. **Dereference first and then await**: `applyPreset` will only be empty at the entrance. If during await
  /// `_nativePlayer` still points to the old object, and the concurrent preset will be written directly to the destroyed mpv;
  /// 2. **The caller must wait for `detach()` to complete before `player.dispose()`**: media_kit
  /// `setProperty` has await inside (waiting for the player to initialize) and **does not hold a lock**, which is the same as `dispose()`
  /// During concurrency, mpv ctx may have been released, and the restored `mpv_set_property_string` is
  /// use-after-free ⇒ CRASH_NATIVE (crashes for which the system does not provide a trace).
  Future<void> detach() async {
    _isEnabled = false;
    final player = _nativePlayer;
    _nativePlayer = null;
    if (player == null) return;
    try {
      await player.setProperty('af', '');
    } catch (_) {}
  }

  /// Disassociate and clear the filter only if the currently associated one is [player].
  ///
  /// For use in "rebuilding player" scenarios (such as video soft/hard decoding switching): the new
  /// player on that road may have completed `attach`, and unconditional `detach()` will clear `af`
  /// of the **new** player together, which is manifested as "the equalizer mysteriously fails after
  /// switching decoding."
  Future<void> detachIfAttached(NativePlayer player) async {
    if (!identical(_nativePlayer, player)) return;
    await detach();
  }

  /// Apply preset.
  Future<bool> applyPreset(EqPreset preset) async {
    _currentPreset = preset;
    if (!_isEnabled || _nativePlayer == null) return false;
    // Only the bass preset requires peak compression protection (significantly boosting low frequencies prone to clipping), the rest of the presets keep the link pure to preserve loudness differences
    final needCompression = preset == EqPreset.bass;
    return _applyGains(preset.bandGainsDb, enablePeakCompression: needCompression);
  }

  /// Construct the lavfi equalizer filter string and apply it. Format:
  /// lavfi=[equalizer=f=freq1:g=gain1,equalizer=f=freq2:g=gain2,...] Each frequency band is an
  /// independent equalizer filter instance, connected in series with commas to form a filter chain.
  /// The unit of gain is dB (floating point number), for example, 5.0 = 5 dB, range -12.0 ~ +12.0
  /// dB
  ///
  /// [enablePeakCompression]: When true, an acompressor peak compression is added at the end of the
  /// link, which only suppresses the peaks that exceed the threshold (anti-clipping), and does not
  /// perform gain compensation for the entire section, so it does not change the sense of loudness
  /// difference between each preset.
  Future<bool> _applyGains(List<double> gainsDb, {bool enablePeakCompression = false}) async {
    try {
      final player = _nativePlayer;
      if (player == null) return false;

      // When all gains are 0, clear af directly and return to the original sound (avoiding meaningless filtering links)
      final allZero = gainsDb.take(10).every((g) => g == 0);
      if (allZero) {
        debugPrint('[EQ] All gain is 0, clear af (original sound)');
        await player.setProperty('af', '');
        return true;
      }

      // mpv default 10-band equalizer frequency (Hz)
      const frequencies = [31.25, 62.5, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0];

      // Each band is constructed as a separate equalizer filter instance:
      // equalizer=f=freq:g=gain
      // Multiple instances are concatenated with commas (filter chain), and repeated f=/g= parameters cannot be used (they will be overwritten).
      final filters = <String>[];
      for (var i = 0; i < 10 && i < gainsDb.length; i++) {
        // Limit range: -12.0 ~ +12.0 dB, to prevent howling
        final gain = gainsDb[i].clamp(-12.0, 12.0);
        // Keep two decimal places to avoid too long floating point strings
        final gainStr = gain.toStringAsFixed(1);
        filters.add('equalizer=f=${frequencies[i]}:g=$gainStr');
      }

      // Optional: Peak compression (bass preset only). The acompressor only starts when the signal exceeds threshold(-3dB),
      // Suppress peaks to prevent clipping; disable level/makeup gain, so the overall loudness is not changed and differences between presets are retained.
      if (enablePeakCompression) {
        filters.add('acompressor=threshold=-3dB:ratio=4:attack=5:release=50:knee=2');
      }

      final filterString = 'lavfi=[${filters.join(',')}]';
      debugPrint('[EQ] Apply filter: $filterString');
      await player.setProperty('af', filterString);

      // Verify whether the filter is really accepted by mpv: some Android libmpv lacks libavfilter,
      // After setting lavfi, it will be muted (af is actually empty or not effective). If the af read back does not contain equalizer,
      // It means that the device does not support this filter chain. Clear af to restore the original audio and avoid the "silent" problem.
      try {
        final result = await player.getProperty('af');
        debugPrint('[EQ] Current af attribute: $result');
        final afStr = result.toString();
        if (!afStr.contains('equalizer')) {
          debugPrint('[EQ] The device does not support this audio filter, clear af to restore sound');
          await player.setProperty('af', '');
          return false;
        }
      } catch (verifyErr) {
        debugPrint('[EQ] Failed to read af, clear af to restore sound: $verifyErr');
        try {
          await player.setProperty('af', '');
        } catch (_) {}
        return false;
      }

      return true;
    } catch (e) {
      debugPrint('[EQ] Failed to apply equalizer: $e');
      return false;
    }
  }

  /// Clear the equalizer effect.
  Future<void> reset() async {
    _currentPreset = EqPreset.flat;
    if (!_isEnabled || _nativePlayer == null) return;
    try {
      // Set all band gain to 0
      await _applyGains([0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
    } catch (_) {}
  }
}
