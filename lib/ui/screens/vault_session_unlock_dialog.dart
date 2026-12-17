import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../services/vault_service.dart';
import '../../services/vault_biometric_store.dart';
import '../../services/biometric_auth_helper.dart';
import '../../services/preferences_service.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

/// The dialog at the bottom of the safe "session unlock" verification.
///
/// Used for secondary confirmation before performing encryption-related operations: If the user has
/// not unlocked the safe since launching the application this time, any operation that accesses the
/// encrypted file (open/rename/copy/move/delete/paste) will pop up this bottom panel to verify the
/// safe password (or fingerprint); after successful verification, it will be written to the process
/// memory state [VaultService.markSessionUnlocked], and subsequent operations within this session
/// will no longer pop up.
///
/// The difference from [VaultLockScreen]: this dialog does not enter the safe page, but is only an
/// access control verification. If the verification is passed, `true` will be called back, and the
/// caller will continue to perform the original operation.
///
/// Priority of unlocking method (consistent with "Start Application Protection" and "Remote
/// Guard"): When fingerprint is enabled (security setting switch is on + saved credentials + device
/// support), the system fingerprint will automatically pop up when entering the dialog; only the
/// user has explicitly unlocked with a password last time
/// (`VaultBiometricStore.readPreferredUnlock` == `'password'`), the password input will be used by
/// default. Fingerprint cancellation/failure → Return to the bottom password box, the cursor will
/// be automatically positioned, and the fingerprint icon button can still be retried manually.
class VaultSessionUnlockBottomSheet extends StatefulWidget {
  const VaultSessionUnlockBottomSheet({super.key});

  @override
  State<VaultSessionUnlockBottomSheet> createState() =>
      _VaultSessionUnlockBottomSheetState();
}

class _VaultSessionUnlockBottomSheetState
    extends State<VaultSessionUnlockBottomSheet> {
  String _inputBuffer = '';
  String _message = '';
  bool _isError = false;
  bool _checking = false;
  final TextEditingController _textController = TextEditingController();

  bool _biometricAvailable = false;
  bool _biometricEnabled = false;

  /// Is this time "the fingerprint will pop up automatically when the dialog appears"?
  ///
  /// The policy is consistent with "Enable Application Protection" and "Remote Guard" (see
  /// remote_guard_screen.dart): Fingerprint enabled + device support + password not explicitly
  /// selected last time → give priority to fingerprint.
  bool _willAutoBiometric = false;

  /// The automatic dialog is only triggered once to avoid repeatedly raising the system dialog
  /// during setState/reconstruction.
  bool _autoPromptedBiometric = false;

  final FocusNode _focusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    _initBiometric();
  }

  @override
  void dispose() {
    _focusNode.dispose();
    _textController.dispose();
    super.dispose();
  }

  /// Move the cursor to the password input box (equivalent to the old version of `autofocus`, but
  /// changed to trigger on demand).
  void _focusPasswordField() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusNode.requestFocus();
    });
  }

  Future<void> _initBiometric() async {
    try {
      final available = await BiometricAuthHelper.auth.getAvailableBiometrics();
      final enabled = (await VaultBiometricStore.hasCredential()) &&
          PreferencesService.getBiometricUnlockEnabled();
      // Preferred unlocking methods share the same semantics as vault_lock_screen / remote_guard_screen:
      // Only when the user has unlocked with password **clearly** last time will the fingerprint not be automatically displayed; there is no record (new user, or just in
      // Turn on the fingerprint switch in the security settings) and always give priority to fingerprints - this is exactly the feedback to be fixed this time.
      final preferred = await VaultBiometricStore.readPreferredUnlock();
      if (!mounted) return;
      final willAuto = available.isNotEmpty && enabled && preferred != 'password';
      setState(() {
        _biometricAvailable = available.isNotEmpty;
        _biometricEnabled = enabled;
        _willAutoBiometric = willAuto;
      });
      if (!willAuto) {
        _focusPasswordField();
        return;
      }
      // The bottom dialog has its own entry animation. If you immediately pull up the system fingerprint dialog, the animation will steal the focus (some ROM simply
      // not playing). Wait one frame for the animation to basically complete before triggering.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        Future.delayed(const Duration(milliseconds: 280), () {
          if (!mounted || _autoPromptedBiometric) return;
          _autoPromptedBiometric = true;
          _onFingerprint();
        });
      });
    } catch (_) {
      // The device does not support biometrics: silently downgrade to manual input (cursor still needs to be given to the password box)
      _focusPasswordField();
    }
  }

  void _onTextChanged(String value) {
    final cleaned = value.replaceAll('\n', '');
    if (cleaned.length > 64) {
      _textController.text = cleaned.substring(0, 64);
      _textController.selection = TextSelection.fromPosition(
        TextPosition(offset: _textController.text.length),
      );
      return;
    }
    setState(() {
      _isError = false;
      _inputBuffer = cleaned;
    });
  }

  void _showError(String msg) {
    HapticFeedback.heavyImpact();
    if (mounted) {
      setState(() {
        _inputBuffer = '';
        _textController.clear();
        _isError = true;
        _message = msg;
      });
    }
  }

  Future<void> _submit() async {
    final pw = _inputBuffer;
    if (pw.length < 4) {
      _showError(L10n.of(context).vault_min_length);
      return;
    }
    setState(() => _checking = true);
    final success = await VaultService.verifyPassword(pw);
    if (!mounted) return;
    setState(() => _checking = false);
    if (success) {
      HapticFeedback.mediumImpact();
      VaultService.markSessionUnlocked();
      Navigator.of(context).pop(true);
    } else {
      _showError(L10n.of(context).vault_incorrect_password);
    }
  }

  Future<void> _onFingerprint() async {
    if (_checking) return;
    try {
      final did = await BiometricAuthHelper.authenticate(
        context,
        scenario: BiometricScenario.vault,
      );
      // The user cancels in the system dialog (or the automatic dialog fails): no error message is displayed, and the focus is given to the password box.
      // Let the user directly enter manually - the old version will return silently and the user will not see any feedback.
      if (!did) {
        if (mounted) _focusNode.requestFocus();
        return;
      }
      final pw = await VaultBiometricStore.read();
      if (pw != null && await VaultService.verifyPassword(pw)) {
        HapticFeedback.mediumImpact();
        VaultService.markSessionUnlocked();
        if (mounted) Navigator.of(context).pop(true);
      } else {
        _showError(L10n.of(context).vault_incorrect_password);
      }
    } catch (_) {
      _showError(L10n.of(context).vault_fingerprint_failed);
      if (mounted) _focusNode.requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        // Intercepting the system return key: The user must explicitly "cancel" or pass the verification to avoid accidentally touching the return key to bypass the access control.
        if (!didPop) Navigator.of(context).pop(false);
      },
      child: Container(
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.12),
              blurRadius: 24,
              offset: const Offset(0, -4),
            ),
          ],
        ),
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 24),
                Row(
                  children: [
                    Icon(
                      Broken.lock,
                      size: 26,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(width: 12),
                    Text(
                      l10n.msgbb590f19,
                      style: theme.textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  _isError
                      ? _message
                      // When automatically fingerprinting, it prompts "Use fingerprint to unlock" to let the user know that the system dialog is about to/has appeared;
                      // After cancellation or failure _isError will overwrite it with the specific error.
                      : (_willAutoBiometric
                          ? l10n.vault_fingerprint
                          : l10n.vault_enter_password),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: _isError
                        ? theme.colorScheme.error
                        : theme.colorScheme.onSurface.withValues(alpha: 0.65),
                  ),
                ),
                const SizedBox(height: 20),
                TextField(
                  controller: _textController,
                  focusNode: _focusNode,
                  onChanged: _onTextChanged,
                  obscureText: true,
                  keyboardType: TextInputType.visiblePassword,
                  autocorrect: false,
                  enableSuggestions: false,
                  // Deliberately do not use autofocus: whether to focus is determined by "whether there is an automatic fingerprint"
                  // (See _focusPasswordField), otherwise the keyboard will compete with the system fingerprint dialog for focus.
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 18,
                    letterSpacing: 4,
                    fontWeight: FontWeight.bold,
                  ),
                  decoration: InputDecoration(
                    hintText: l10n.vault_pwd_alphanumeric,
                    hintStyle: TextStyle(
                      fontSize: 13,
                      letterSpacing: 0.3,
                      fontWeight: FontWeight.normal,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                    ),
                    filled: true,
                    fillColor: theme.brightness == Brightness.dark
                        ? Colors.white.withValues(alpha: 0.04)
                        : Colors.black.withValues(alpha: 0.02),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(16),
                      borderSide: BorderSide.none,
                    ),
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
                  ),
                  onSubmitted: (_) => _submit(),
                ),
                const SizedBox(height: 24),
                Row(
                  children: [
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(false),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      child: Text(l10n.ui_cancel),
                    ),
                    if (_biometricAvailable && _biometricEnabled) ...[
                      const SizedBox(width: 8),
                      IconButton(
                        onPressed: _onFingerprint,
                        icon: Icon(
                          Broken.finger_scan,
                          size: 26,
                          color: theme.colorScheme.primary,
                        ),
                        tooltip: l10n.vault_fingerprint,
                      ),
                    ],
                    const Spacer(),
                    FilledButton(
                      onPressed: _checking ? null : _submit,
                      style: FilledButton.styleFrom(
                        backgroundColor: theme.colorScheme.primary,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 24,
                          vertical: 14,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      child: _checking
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Text(l10n.vault_unlock),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The safe session unlocks the gate.
///
/// - If this startup has been unlocked ([VaultService.isSessionUnlocked]), return directly to `true`;
/// - Otherwise [VaultSessionUnlockBottomSheet] will pop up to verify the safe password/fingerprint,
/// Returns `true` on success (and marks the session as unlocked), returns `false` on cancellation or verification failure.
///
/// The caller should abort the current **plaintext export** operation
/// (decryption/preview/export/permanent deletion) when returning `false`; encryption belongs to the
/// "protection direction" and this gate is not set (from 2026-10-02, all encryption entrances have
/// been changed to the main password check).
///
/// ⚠️ If the user has not set a safe password (theoretically, the safe page will guide you to set
/// it first), there is no access control to verify, and the user will be released directly (return
/// to `true`) to avoid locking the user into a state where he cannot continue.
Future<bool> requireVaultSessionUnlock(BuildContext context) async {
  if (VaultService.isSessionUnlocked) return true;
  final set = await VaultService.isPasswordSet();
  if (!set) return true;
  final result = await showModalBottomSheet<bool>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    isDismissible: false,
    enableDrag: false,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (_) => const VaultSessionUnlockBottomSheet(),
  );
  return result == true;
}
