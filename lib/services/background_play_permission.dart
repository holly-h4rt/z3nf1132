import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../l10n/generated/app_localizations.dart';
import 'audio_background_handler.dart';

/// Diagnosis of "Notification Permission Application" and "Is the Notification Bar Really
/// Effective" shared by background playback.
///
/// The audio player and video player share the same implementation, ensuring that the prompt copy
/// and judgment caliber at both ends are exactly the same. 2026-09-27 User feedback: After the
/// video is turned on in the background, the notification permission is not prompted like the
/// audio, so the logic on the audio side is extracted and shared.
class BackgroundPlayPermission {
  BackgroundPlayPermission._();

  /// Audio_service configuration for media notifications (audio/video share the same notification
  /// channel).
  static const _audioServiceConfig = AudioServiceConfig(
    androidNotificationChannelId: 'com.n1g31.z3nf113.audio.v2',
    androidNotificationChannelName: 'Z3nF113 Audio Player',
    // ⚠️ Same as above (`main.dart` of AudioService.init): must point to the
    // `res/raw/keep.xml` notification small icon, otherwise it will be cropped by shrinkResources resulting in setSmallIcon(0).
    androidNotificationIcon: 'drawable/ic_stat_z3nf113',
    androidShowNotificationBadge: true,
    androidStopForegroundOnPause: false,
    androidNotificationClickStartsActivity: false,
    notificationColor: Color(0xFF6200EE),
  );

  /// Apply for notification permission (required for Android 13+, otherwise the system will
  /// directly block media notifications; lower versions will not pop up the box).
  ///
  /// * Return `true` - granted, the caller can continue to hang the player to the notification bar;
  /// * Return to `false` - not granted, "Notification permission required..." prompt has popped up (with "Go to Settings" button),
  /// The caller must return directly, otherwise no control will appear in the notification bar after attaching.
  static Future<bool> ensureGranted(BuildContext context) async {
    bool granted = true;
    try {
      final status = await Permission.notification.request();
      granted = status.isGranted;
    } catch (e) {
      debugPrint('[Z3nF113] Error requesting notification permission: $e');
      granted = false;
    }
    if (granted) return true;
    if (!context.mounted) return false;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(L10n.of(context).msg_notification_permission_denied),
        backgroundColor: Colors.redAccent,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        duration: const Duration(seconds: 6),
        action: SnackBarAction(
          label: L10n.of(context).msg_open_settings,
          textColor: Colors.white,
          onPressed: () async {
            await openAppSettings();
          },
        ),
      ),
    );
    return false;
  }

  /// Diagnose whether the notification bar actually works.
  ///
  /// `audio_service` On some ROM "no errors are thrown but notifications are not displayed"
  /// (foreground service fails to start, notification channels are disabled, battery optimization
  /// restrictions, etc.), the user must actively detect and prompt the user, otherwise the user
  /// will only see "background playback is turned on but there is nothing in the notification bar".
  ///
  /// Check order:
  /// 1. Whether the media notification link is initialized successfully (if it fails, the notification is completely impossible to display, try to re-initialize it again);
  /// 2. Notify whether the permission is really granted (some ROM under `request()` do not pop up but directly return rejection);
  /// 3. Whether `playbackState` contains controls (empty means the front-end service is not registered);
  /// 4. Whether the notification channel exists and is enabled (not displayed when the Android 8+ channel is set to IMPORTANCE_NONE).
  ///
  /// [isActive] Normally passes `() => mounted` - the diagnosis is executed with a delay of 1.5s,
  /// during which the page may have been destroyed. [onReattach] Remount the player after the media
  /// notification link is successfully reinitialized (pass null to skip).
  static Future<void> diagnose(
    BuildContext context, {
    required bool Function() isActive,
    Future<void> Function()? onReattach,
  }) async {
    await Future.delayed(const Duration(milliseconds: 1500));
    if (!isActive()) return;

    try {
      // 1. Whether the media notification link is initialized successfully (Android 13+ uses Media3 bridging, and lower versions use audio_service)
      if (!isAudioServiceInitialized) {
        bool reInitOk = false;
        try {
          await AudioService.init(
            builder: () => getAudioHandler(),
            config: _audioServiceConfig,
          );
          isAudioServiceInitialized = true;
          reInitOk = true;
          debugPrint('[Z3nF113] Media notification re-init succeeded');
        } catch (e) {
          debugPrint('[Z3nF113] Media notification re-init failed: $e');
        }

        if (!reInitOk) {
          if (!isActive()) return;
          _show(context, L10n.of(context).msg_audio_service_init_failed);
          return;
        }

        // After successful re-initialization, you need to re-attach: the previous attach may not be registered to the Media3 bridge.
        if (onReattach != null && isActive()) {
          await onReattach();
        }
        await Future.delayed(const Duration(milliseconds: 800));
        if (!isActive()) return;
      }

      // 2. Recheck notification authority
      final notifStatus = await Permission.notification.status;
      if (!notifStatus.isGranted) {
        if (!isActive()) return;
        _show(
          context,
          L10n.of(context).msg_notification_not_granted,
          openSettings: true,
        );
        return;
      }

      // 3. Check whether playbackState contains controls (empty ⇒ front-end service registration failed, usually ROM limit)
      if (getAudioHandler().playbackState.value.controls.isEmpty) {
        if (!isActive()) return;
        _show(
          context,
          L10n.of(context).msg_notification_blocked_hint,
          openSettings: true,
        );
        return;
      }

      // 4. Check whether the notification channel is disabled by the system or user (Android 8+)
      if (Platform.isAndroid) {
        try {
          const channel = MethodChannel('com.n1g31.z3nf113/notifications');
          final result = await channel.invokeMethod<Map>(
            'checkAudioChannelStatus',
          );
          if (result != null) {
            final exists = result['exists'] as bool? ?? true;
            final enabled = result['enabled'] as bool? ?? true;
            if (!exists) {
              // Channel does not exist - audio_service may not have created the channel correctly
              if (isActive() && isAudioServiceInitialized) {
                _show(
                  context,
                  L10n.of(context).msg_notification_blocked_hint,
                  openSettings: true,
                );
              }
              return;
            }
            if (!enabled) {
              // The channel exists but is disabled - the user turned off the notification channel in the system settings
              if (!isActive()) return;
              _show(
                context,
                L10n.of(context).msg_notification_channel_disabled,
                openSettings: true,
              );
              return;
            }
          }
        } catch (e) {
          debugPrint('[Z3nF113] checkAudioChannelStatus error: $e');
          // Native method call failure does not block the diagnostic process
        }
      }
    } catch (e) {
      debugPrint('[Z3nF113] Notification diagnosis error: $e');
    }
  }

  /// Diagnosis failure prompt: orange background, 8 seconds, with "Go to Settings" button.
  static void _show(
    BuildContext context,
    String message, {
    bool openSettings = false,
  }) {
    if (!context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: Colors.deepOrange,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 8),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        action: openSettings
            ? SnackBarAction(
                label: L10n.of(context).msg_open_settings,
                textColor: Colors.white,
                onPressed: () async {
                  await openAppSettings();
                },
              )
            : null,
      ),
    );
  }
}
