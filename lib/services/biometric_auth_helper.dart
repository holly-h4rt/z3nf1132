import 'package:flutter/material.dart';
// ignore: depend_on_referenced_packages
import 'package:local_auth/local_auth.dart';
// ignore: depend_on_referenced_packages
import 'package:local_auth_android/local_auth_android.dart';

import '../l10n/generated/app_localizations.dart';

/// Biometric (fingerprint/face) verification scenarios.
///
/// Determine the title and description text of the system dialog. The three scenarios share the
/// same credentials ([VaultBiometricStore]), but the business semantics that users see in the
/// dialog are different. The corresponding copy must be given separately to avoid the word "Remote
/// Guard" appearing on the "Start Application Protection" dialog.
enum BiometricScenario {
  /// safe unlock
  vault,

  /// Remote Guard: Authentication before accessing remote servers
  remoteGuard,

  /// Startup application protection: Verification before cold booting into the application
  appLock,

  /// Security settings: Verification before entering the security settings page
  securitySettings,
}

/// Unified biometric verification portal.
///
/// Localization of package system dialog copy:
/// - Android `BiometricPrompt` title/subtitle/cancel button by
/// [AndroidAuthMessages] is provided (if not passed, it will fall back to the default English string built into the plug-in);
/// - The description copy `localizedReason` (description for Android) switches with the scene.
///
/// Each caller only needs to declare [BiometricScenario], and there is no need to assemble the copy
/// separately.
class BiometricAuthHelper {
  BiometricAuthHelper._();

  static final LocalAuthentication _auth = LocalAuthentication();

  /// For the caller to reuse the same instance for capability testing (`getAvailableBiometrics`,
  /// etc.).
  static LocalAuthentication get auth => _auth;

  /// System biometric verification pops up and returns whether passed.
  ///
  /// User cancellation or verification failure will throw `PlatformException`, and the caller
  /// decides whether to prompt.
  static Future<bool> authenticate(
    BuildContext context, {
    required BiometricScenario scenario,
  }) async {
    final l10n = L10n.of(context);

    final String title;
    final String reason;
    switch (scenario) {
      case BiometricScenario.vault:
        title = l10n.cat_vault;
        reason = l10n.biometric_reason_vault;
        break;
      case BiometricScenario.remoteGuard:
        title = l10n.ui_remote_guard;
        reason = l10n.biometric_reason_remote_guard;
        break;
      case BiometricScenario.appLock:
        title = l10n.ui_app_lock;
        reason = l10n.biometric_reason_app_lock;
        break;
      case BiometricScenario.securitySettings:
        title = l10n.ui_security_settings;
        reason = l10n.biometric_reason_security_settings;
        break;
    }

    return _auth.authenticate(
      localizedReason: reason,
      biometricOnly: true,
      authMessages: <AuthMessages>[
        AndroidAuthMessages(
          signInTitle: title,
          signInHint: l10n.biometric_verify_hint,
          cancelButton: l10n.ui_cancel,
        ),
      ],
    );
  }
}
