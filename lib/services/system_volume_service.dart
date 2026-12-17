import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// System media volume (STREAM_MUSIC) services: read/set + change listening.
///
/// * Read and write multiplex the existing naked channel of the video player `com.n1g31.z3nf113/volume`
/// (getStreamVolume/setStreamVolume, native AudioManager implementation);
/// * Change listening goes to `com.n1g31.z3nf113/volume_events` (registration system in MainActivity
/// VOLUME_CHANGED_ACTION receiver, forward only STREAM_MUSIC) - bottom of audio player
/// The volume buttons in the toolbar rely on **two-way synchronization** with the system media volume: volume keys / system panel changes
/// It is reflected in the button icon in real time, and the real system volume is written when the button is dragged.
class SystemVolumeService {
  SystemVolumeService._();
  static final SystemVolumeService instance = SystemVolumeService._();

  static const MethodChannel _channel =
      MethodChannel('com.n1g31.z3nf113/volume');
  static const EventChannel _events =
      EventChannel('com.n1g31.z3nf113/volume_events');

  /// Current media volume (0..1). Just use [ValueListenableBuilder] to monitor the UI.
  final ValueNotifier<double> volume = ValueNotifier<double>(0.5);

  /// The last non-zero volume (for mute restoration). Initial value 0.5: If it is mute at startup,
  /// it will be restored to half.
  double _lastNonZero = 0.5;
  StreamSubscription<dynamic>? _sub;

  /// Idempotent initialization: read current volume + subscribe to system volume changes. Just call
  /// it when the play page/control enters.
  Future<void> ensureInitialized() async {
    if (_sub != null) return;
    try {
      final v = await _channel.invokeMethod<double>('getStreamVolume');
      if (v != null && v >= 0) {
        volume.value = v.clamp(0.0, 1.0);
        if (volume.value > 0.001) _lastNonZero = volume.value;
      }
    } catch (_) {
      // Failure to read (missing channel, etc.) does not affect any other functions, and the UI works according to the local state.
    }
    try {
      _sub = _events.receiveBroadcastStream().listen(
        (dynamic v) {
          final d = (v as num?)?.toDouble();
          if (d == null) return;
          volume.value = d.clamp(0.0, 1.0);
          if (volume.value > 0.001) _lastNonZero = volume.value;
        },
        onError: (Object e) {
          // Abnormalities such as the system broadcast receiver being recycled by the system: Leave it blank and resubscribe next time you enter the page.
          _sub = null;
        },
        cancelOnError: true,
      );
    } catch (_) {}
  }

  Future<void> dispose() async {
    await _sub?.cancel();
    _sub = null;
  }

  /// Set system media volume (0..1). Local values are echoed immediately, and the UI will not be
  /// rolled back if native writing fails.
  Future<void> setVolume(double v) async {
    final nv = v.clamp(0.0, 1.0);
    volume.value = nv;
    if (nv > 0.001) _lastNonZero = nv;
    try {
      await _channel.invokeMethod('setStreamVolume', {'volume': nv});
    } catch (_) {}
  }

  /// Tap: Mute/restore to the volume before muting.
  Future<void> toggleMute() async {
    if (volume.value > 0.001) {
      await setVolume(0.0);
    } else {
      await setVolume(_lastNonZero > 0.001 ? _lastNonZero : 0.5);
    }
  }
}
