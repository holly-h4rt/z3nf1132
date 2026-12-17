import 'dart:io';

import 'package:flutter/material.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

import '../../services/preferences_service.dart';

/// Current version of the Privacy Policy.
///
/// When the policy content is substantially changed, **must +1**: all users who have agreed to the
/// old version will see the consent dialog again the next time they are started (compliance
/// requirements: consent needs to be obtained again after the change; see main.dart version check).
const int kPrivacyPolicyVersion = 1;

/// Consent popup on first startup/policy update.
///
/// Return true = The version number has been agreed and written; false will not be returned under
/// the normal path - if the user clicks "Disagree", a confirmation box will pop up first. If the
/// user confirms and exits, [exit](0) will be directly applied (domestic compliance practice). If
/// the user selects "Continue to view", he will return to this dialog.
Future<bool> showPrivacyPolicyGate(BuildContext context) async {
  final accepted = await _showPrivacyPolicyDialog(context, gateMode: true);
  return accepted ?? false;
}

/// Read-only access to the About page: no Agree/Decline button, just "I Got It".
Future<void> showPrivacyPolicyReadOnly(BuildContext context) async {
  await _showPrivacyPolicyDialog(context, gateMode: false);
}

Future<bool?> _showPrivacyPolicyDialog(
  BuildContext context, {
  required bool gateMode,
}) {
  final l10n = L10n.of(context);
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) {
      final theme = Theme.of(dialogContext);
      return PopScope(
        canPop: false,
        child: Dialog(
          insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 48),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 20, 24, 4),
                child: Row(
                  children: [
                    Icon(
                      Icons.privacy_tip_rounded,
                      color: theme.colorScheme.primary,
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        l10n.ui_privacy_policy_title,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 8, 24, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _para(l10n.privacy_intro),
                      _para(l10n.privacy_perm_storage),
                      _para(l10n.privacy_perm_location),
                      _para(l10n.privacy_perm_others),
                      _para(l10n.privacy_logs),
                      _para(l10n.privacy_local_third),
                      _para(l10n.privacy_rights),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
                child: gateMode
                    ? Row(
                        children: [
                          Expanded(
                            child: OutlinedButton(
                              onPressed: () =>
                                  _confirmExit(dialogContext, l10n),
                              style: OutlinedButton.styleFrom(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 12),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                              child: Text(l10n.ui_privacy_disagree),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            flex: 2,
                            child: FilledButton(
                              onPressed: () async {
                                // The version number is placed upon agreement: the policy will be updated and the order will be reset accordingly.
                                await PreferencesService
                                    .setPrivacyPolicyAcceptedVersion(
                                  kPrivacyPolicyVersion,
                                );
                                if (dialogContext.mounted) {
                                  Navigator.of(dialogContext).pop(true);
                                }
                              },
                              style: FilledButton.styleFrom(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 12),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                              child: Text(l10n.ui_privacy_agree),
                            ),
                          ),
                        ],
                      )
                    : SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          onPressed: () => Navigator.of(dialogContext).pop(),
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          child: Text(l10n.ui_privacy_read),
                        ),
                      ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// Retention confirmation box after "disagree": continue viewing → return to the policy dialog;
/// exit → end the application immediately.
Future<void> _confirmExit(BuildContext dialogContext, L10n l10n) async {
  final exitConfirmed = await showDialog<bool>(
    context: dialogContext,
    barrierDismissible: false,
    builder: (confirmContext) => AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Text(
        l10n.ui_privacy_exit_title,
        style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
      ),
      content: Text(
        l10n.ui_privacy_exit_body,
        style: const TextStyle(fontSize: 14, height: 1.5),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(confirmContext).pop(false),
          child: Text(l10n.ui_privacy_exit_no),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(confirmContext).colorScheme.error,
          ),
          onPressed: () => Navigator.of(confirmContext).pop(true),
          child: Text(l10n.ui_privacy_exit_yes),
        ),
      ],
    ),
  );
  if (exitConfirmed == true) {
    // dart:io exit ends the process immediately: do not enter the application before agreeing to the privacy policy (compliance requirements).
    exit(0);
  }
}

Widget _para(String text) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Text(
      text,
      style: const TextStyle(fontSize: 13.5, height: 1.55),
    ),
  );
}

/// **Full-screen consent page** at first startup/policy update (intercepted in the build tree,
/// dialog no longer used).
///
/// ⚠️ Why not dialog: `context` of the application root State is located **above** the MaterialApp.
/// From `showDialog`, `L10n.of(context)` cannot get Localizations (return null), and the Navigator
/// cannot reach it - the dialog throws an exception, the caller's await chain is broken, and the
/// permission check is never executed: the symptom is "The black/white screen starts for a long
/// time after overwriting the installation, and it is restored after switching to the taskbar (and
/// bypassing the protocol, Compliance vulnerability)" (2026-10-30 user feedback). A fullscreen page
/// as a top of `home` has none of these timing/context issues: it's just the first frame itself.
///
/// Agree → place the version number and call back [onAccepted] (the caller will continue to apply
/// for permission accordingly, compliance order: agreement first); disagree → retain confirmation →
/// [exit](0).
class PrivacyGateScreen extends StatelessWidget {
  final VoidCallback onAccepted;

  const PrivacyGateScreen({super.key, required this.onAccepted});

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 32, 24, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.privacy_tip_rounded,
                            color: theme.colorScheme.primary,
                            size: 26,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              l10n.ui_privacy_policy_title,
                              style: const TextStyle(
                                fontSize: 20,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 18),
                      _para(l10n.privacy_intro),
                      _para(l10n.privacy_perm_storage),
                      _para(l10n.privacy_perm_location),
                      _para(l10n.privacy_perm_others),
                      _para(l10n.privacy_logs),
                      _para(l10n.privacy_local_third),
                      _para(l10n.privacy_rights),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => _confirmExit(context, l10n),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 13),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        child: Text(l10n.ui_privacy_disagree),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 2,
                      child: FilledButton(
                        onPressed: () async {
                          await PreferencesService.setPrivacyPolicyAcceptedVersion(
                            kPrivacyPolicyVersion,
                          );
                          onAccepted();
                        },
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 13),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        child: Text(l10n.ui_privacy_agree),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
