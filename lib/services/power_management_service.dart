import 'dart:io';
import 'package:flutter/services.dart';

/// Power management service: requests battery optimization exemption and a wake
/// lock during background playback so system sleep does not interrupt audio.
class PowerManagementService {
  static const MethodChannel _channel = MethodChannel('com.n1g31.z3nf113/power_manager');

  /// Check whether battery optimization is already ignored.
  static Future<bool> isIgnoringBatteryOptimizations() async {
    if (!Platform.isAndroid) return true;
    try {
      final result = await _channel.invokeMethod<bool>('isIgnoringBatteryOptimizations');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Request battery optimization exemption (opens the system settings page).
  static Future<bool> requestIgnoreBatteryOptimizations() async {
    if (!Platform.isAndroid) return false;
    try {
      final result = await _channel.invokeMethod<bool>('requestIgnoreBatteryOptimizations');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Acquire a wake lock to keep the CPU running during background playback.
  static Future<void> acquireWakeLock() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('acquireWakeLock');
    } catch (_) {}
  }

  /// Release the wake lock.
  static Future<void> releaseWakeLock() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('releaseWakeLock');
    } catch (_) {}
  }
}
