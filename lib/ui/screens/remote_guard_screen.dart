import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../services/remote_guard_service.dart';
import '../../services/vault_biometric_store.dart';
import '../../services/biometric_auth_helper.dart';
import '../../services/preferences_service.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

/// Remote protection page mode
enum RemoteGuardMode {
  /// Drawer "remote protection" entrance: not set PIN → setup process; set → enter the management
  /// panel after verification
  entry,

  /// Access guard: only verify PIN, pop(true) after passing
  gate,

  /// Only set PIN (without changing the remote guard/start protection switch), pop(true) after
  /// successful setting
  setupPinOnly,

  /// Security Settings Set a password for the first time: both the title and copy are "Security
  /// Settings", pop(true) after successful setting
  setupSecurityPin,

  /// Start application protection gate: callback [onUnlocked] after verification PIN, no pop
  appLock,

  /// Security settings gate: pop(true) after verifying PIN, used to enter the security settings
  /// page
  securityGate,

  /// Modify PIN: After verifying the current PIN, directly enter the process of "Enter new PIN →
  /// Confirm → Re-encrypt"
  changePin,
}

/// Remote Access Protection: PIN Setup/Authentication/Modify PIN page.
///
/// Design reference personal safe (VaultLockScreen): same gradient background, password input box (letters/numbers/symbols),
/// Shaking animation, fingerprint unlocking. Main entrance:
/// - [RemoteGuardMode.entry] Management Panel (currently only the modification PIN entrance is reserved)
/// - [RemoteGuardMode.gate] PIN verification before accessing remote content, pop(true) after passing
/// - [RemoteGuardMode.setupPinOnly] only sets PIN, pop(true) after success
/// - [RemoteGuardMode.appLock] Start the application protection gate and call back onUnlocked after verification
/// - [RemoteGuardMode.changePin] Direct access to "Modify PIN" on the homepage of the safe, verify the current PIN and directly enter the password change process
///
/// Note: The remote guard PIN and the safe password share the same set (RemoteGuardService
/// delegates VaultService), so the unlocking input is also the password (letters/numbers/symbols);
/// fingerprint unlocking reuses the same password saved in VaultBiometricStore.
class RemoteGuardScreen extends StatefulWidget {
  final RemoteGuardMode mode;
  /// Only [RemoteGuardMode.appLock] uses: PIN callback after successful verification (used to
  /// notify the outer layer to switch to the main interface)
  final VoidCallback? onUnlocked;

  const RemoteGuardScreen({
    super.key,
    this.mode = RemoteGuardMode.entry,
    this.onUnlocked,
  });

  @override
  State<RemoteGuardScreen> createState() => _RemoteGuardScreenState();
}

class _RemoteGuardScreenState extends State<RemoteGuardScreen>
    with SingleTickerProviderStateMixin {
  bool _checking = true;
  bool _isPinSet = false;

  // Page flow: pinEntry (keyboard) → manage (management panel)
  bool _showManage = false;

  // PIN Input process status
  bool _isConfirmMode = false; // First time setup: waiting for secondary confirmation
  String _tempPin = '';
  String _inputBuffer = '';
  String _message = '';
  bool _isError = false;
  final TextEditingController _textController = TextEditingController();

  // Modify PIN process status
  bool _isChangingPin = false; // Are you in the "Modify PIN" process?
  bool _oldPinVerified = false; // Whether the current PIN has been verified
  String _oldPin = ''; // Authenticated current PIN (for re-encryption)
  bool _changingProgress = false; // Re-encryption in progress (display progress, disable return)

  // Biometrics
  bool _biometricAvailable = false;
  bool _biometricEnabled = false;

  // Fingerprint verification will pop up automatically (avoid popping up the system keyboard at the same time)
  bool _willAutoBiometric = false;

  late final AnimationController _shakeController;

  @override
  void initState() {
    super.initState();
    _shakeController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 350),
    );
    _initState();
  }

  Future<void> _initState() async {
    final pinSet = await RemoteGuardService.isPinSet();
    if (!mounted) return;
    // biometric status
    bool available = false;
    bool enabled = false;
    try {
      final bios = await BiometricAuthHelper.auth.getAvailableBiometrics();
      available = bios.isNotEmpty;
      enabled = (await VaultBiometricStore.hasCredential()) &&
          PreferencesService.getBiometricUnlockEnabled();
    } catch (_) {
      // Device does not support biometrics: silent downgrade to manual input
    }
    final preferred = await VaultBiometricStore.readGuardPreferredUnlock();
    if (!mounted) return;
    setState(() {
      _isPinSet = pinSet;
      _checking = false;
      _biometricAvailable = available;
      _biometricEnabled = enabled;
      // entry mode: PIN has been set and unlocked → manage the panel directly, otherwise the keyboard process
      if (widget.mode == RemoteGuardMode.entry &&
          pinSet &&
          RemoteGuardService.isUnlocked) {
        _showManage = true;
      }
      _message = _initialMessage();
    });
    // Start the protection gate: If PIN is not set (theoretically not, because the preconditions for enabling it have been verified), it will be released directly.
    if (widget.mode == RemoteGuardMode.appLock && !pinSet) {
      widget.onUnlocked?.call();
      return;
    }

    // Modify PIN mode: if PIN is set, enter the encryption process directly; if it is not set, exit directly
    if (widget.mode == RemoteGuardMode.changePin) {
      if (pinSet) {
        _startChangePin();
      } else {
        Navigator.pop(context, false);
      }
    }

    // Access Guard/Start Gate/Security Setting Gate: If fingerprint is preferred and available, biometric identification will automatically pop up when entering the page
    final willAutoBiometric =
        (widget.mode == RemoteGuardMode.gate ||
                widget.mode == RemoteGuardMode.appLock ||
                widget.mode == RemoteGuardMode.securityGate) &&
            pinSet &&
            available &&
            enabled &&
            preferred == 'biometric';
    setState(() => _willAutoBiometric = willAutoBiometric);
    if (willAutoBiometric) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _onFingerprint();
      });
    }
  }

  /// The main title of the page: "Start Application Protection" is displayed when activating the
  /// application protection gate, "Security Settings" is displayed when related to security
  /// settings, and "Remote Guard" is displayed in other scenes.
  String get _screenTitle {
    final l10n = L10n.of(context);
    if (widget.mode == RemoteGuardMode.appLock) return l10n.ui_app_lock;
    if (widget.mode == RemoteGuardMode.securityGate ||
        widget.mode == RemoteGuardMode.setupSecurityPin) {
      return l10n.ui_security_settings;
    }
    return l10n.ui_remote_guard;
  }

  String _initialMessage() {
    final l10n = L10n.of(context);
    if (!_isPinSet) {
      if (widget.mode == RemoteGuardMode.setupSecurityPin) {
        return l10n.security_set_password_desc;
      }
      return l10n.ui_remote_guard_set_pin;
    }
    if (widget.mode == RemoteGuardMode.appLock) {
      return l10n.ui_app_lock_desc;
    }
    if (widget.mode == RemoteGuardMode.securityGate) {
      return l10n.security_verify_password_desc;
    }
    return l10n.ui_remote_guard_enter_pin;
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
    _shakeController.forward(from: 0.0);
    if (mounted) {
      setState(() {
        _inputBuffer = '';
        _textController.clear();
        _isError = true;
        _message = msg;
      });
    }
  }

  /// Submit current input (Setup/Confirm/Validate/Modify PIN), triggered by unlock button or
  /// keyboard "done".
  Future<void> _submit() async {
    final l10n = L10n.of(context);

    // ── Modify PIN process (verify old PIN → set new PIN → re-encrypt) ──
    if (_isChangingPin) {
      await _handleChangePinInput(l10n);
      return;
    }

    // A) First time setting (or modifying PIN) Step 1: Temporarily save and enter to confirm
    if (!_isPinSet && !_isConfirmMode) {
      setState(() {
        _tempPin = _inputBuffer;
        _inputBuffer = '';
        _textController.clear();
        _isConfirmMode = true;
        _message = widget.mode == RemoteGuardMode.setupSecurityPin
            ? l10n.security_confirm_password
            : l10n.ui_remote_guard_confirm_pin;
      });
      return;
    }

    // B) First time setting (or modification PIN) confirmation: consistent twice → save
    if (!_isPinSet && _isConfirmMode) {
      if (_inputBuffer == _tempPin) {
        HapticFeedback.mediumImpact();
        await RemoteGuardService.setPin(_inputBuffer);
        // Enable fingerprint unlocking: save the password in Keystore and record the preference as password
        try {
          await VaultBiometricStore.save(_inputBuffer);
          await VaultBiometricStore.saveGuardPreferredUnlock('password');
        } catch (_) {}
        if (!mounted) return;
        setState(() {
          _isPinSet = true;
          _isConfirmMode = false;
          _inputBuffer = '';
          _textController.clear();
        });
        if (widget.mode == RemoteGuardMode.setupPinOnly ||
            widget.mode == RemoteGuardMode.setupSecurityPin) {
          // Only set PIN / Set the first password securely, and the caller decides the subsequent actions
          Navigator.pop(context, true);
        } else if (widget.mode == RemoteGuardMode.gate) {
          Navigator.pop(context, true);
        } else if (widget.mode == RemoteGuardMode.appLock) {
          RemoteGuardService.unlockApp();
          widget.onUnlocked?.call();
        } else {
          // entry mode: remote guard protection is enabled by default after successful setting
          await RemoteGuardService.setEnabled(true);
          if (!mounted) return;
          setState(() => _showManage = true);
        }
      } else {
        _showError(l10n.ui_remote_guard_pin_mismatch);
      }
      return;
    }

    // C) PIN is set: Verification
    final success = await RemoteGuardService.verifyPin(_inputBuffer);
    if (!mounted) return;
    if (success) {
      // Password unlocked successfully: Refresh Keystore password + record preference as password
      try {
        await VaultBiometricStore.save(_inputBuffer);
        await VaultBiometricStore.saveGuardPreferredUnlock('password');
      } catch (_) {}
      if (widget.mode == RemoteGuardMode.appLock) {
        HapticFeedback.mediumImpact();
        RemoteGuardService.unlockApp();
        widget.onUnlocked?.call();
        return;
      }
      HapticFeedback.mediumImpact();
      RemoteGuardService.unlock();
      setState(() {
        _inputBuffer = '';
        _textController.clear();
      });
      if (widget.mode == RemoteGuardMode.gate ||
          widget.mode == RemoteGuardMode.securityGate) {
        Navigator.pop(context, true);
      } else {
        setState(() => _showManage = true);
      }
    } else {
      _showError(l10n.ui_remote_guard_wrong_pin);
    }
  }

  /// Fingerprint unlocking: After passing the verification, the password saved in Keystore will be
  /// automatically unlocked and the preference will be recorded as a fingerprint.
  Future<void> _onFingerprint() async {
    final l10n = L10n.of(context);
    try {
      // This page is shared between activating the application protection gate and security settings. The dialog copy needs to be differentiated according to scenarios.
      // Otherwise, you will see the words "Remote Guard" on the "Security Settings" dialog.
      final BiometricScenario scenario;
      if (widget.mode == RemoteGuardMode.appLock) {
        scenario = BiometricScenario.appLock;
      } else if (widget.mode == RemoteGuardMode.securityGate ||
          widget.mode == RemoteGuardMode.setupSecurityPin) {
        scenario = BiometricScenario.securitySettings;
      } else {
        scenario = BiometricScenario.remoteGuard;
      }
      final did = await BiometricAuthHelper.authenticate(
        context,
        scenario: scenario,
      );
      if (!did) return;
      final pw = await VaultBiometricStore.read();
      if (pw == null || !await RemoteGuardService.verifyPin(pw)) {
        _showError(l10n.ui_remote_guard_wrong_pin);
        return;
      }
      try {
        await VaultBiometricStore.saveGuardPreferredUnlock('biometric');
      } catch (_) {}
      if (widget.mode == RemoteGuardMode.appLock) {
        RemoteGuardService.unlockApp();
        widget.onUnlocked?.call();
        return;
      }
      RemoteGuardService.unlock();
      setState(() {
        _inputBuffer = '';
        _textController.clear();
      });
      if (widget.mode == RemoteGuardMode.gate ||
          widget.mode == RemoteGuardMode.securityGate) {
        Navigator.pop(context, true);
      } else if (widget.mode == RemoteGuardMode.changePin) {
        // Biometric identification is equivalent to the current PIN verification passing, directly enter the new PIN
        setState(() {
          _oldPin = pw;
          _oldPinVerified = true;
          _isConfirmMode = false;
          _inputBuffer = '';
          _textController.clear();
          _message = l10n.ui_remote_guard_set_pin;
        });
      } else {
        setState(() => _showManage = true);
      }
    } catch (_) {
      _showError(l10n.ui_remote_guard_wrong_pin);
    }
  }

  /// Modify the input processing of the PIN process: Step 1 Verify the current PIN → Step 2 Enter
  /// the new PIN → Step 3 Perform re-encryption after secondary confirmation
  Future<void> _handleChangePinInput(L10n l10n) async {
    // Step 1: Verify current PIN
    if (!_oldPinVerified) {
      final ok = await RemoteGuardService.verifyPin(_inputBuffer);
      if (!mounted) return;
      if (ok) {
        HapticFeedback.mediumImpact();
        setState(() {
          _oldPin = _inputBuffer;
          _oldPinVerified = true;
          _isConfirmMode = false;
          _inputBuffer = '';
          _textController.clear();
          _message = l10n.ui_remote_guard_set_pin; // Reuse the Setup PIN Code as the new PIN prompt
        });
      } else {
        _showError(l10n.ui_remote_guard_wrong_pin);
      }
      return;
    }

    // Step 2: Enter new PIN (first time)
    if (!_isConfirmMode) {
      setState(() {
        _tempPin = _inputBuffer;
        _inputBuffer = '';
        _textController.clear();
        _isConfirmMode = true;
        _message = l10n.ui_remote_guard_confirm_pin;
      });
      return;
    }

    // Step 3: Second confirmation
    if (_inputBuffer == _tempPin) {
      await _doChangePin(_oldPin, _inputBuffer, l10n);
    } else {
      HapticFeedback.heavyImpact();
      _shakeController.forward(from: 0.0);
      setState(() {
        _inputBuffer = '';
        _textController.clear();
        _isConfirmMode = false;
        _tempPin = '';
        _isError = true;
        _message = l10n.ui_remote_guard_pin_mismatch;
      });
    }
  }

  /// Execute encryption change (delegation VaultService.changePassword)
  ///
  /// The access password and encryption key have been completely decoupled, and changing the
  /// encryption is an instant operation, and there is no need to re-encrypt any files.
  Future<void> _doChangePin(String oldPin, String newPin, L10n l10n) async {
    setState(() {
      _changingProgress = true;
      _inputBuffer = '';
      _textController.clear();
      _isError = false;
      _message = l10n.ui_remote_guard_reencrypting;
    });
    final ok = await RemoteGuardService.changePin(oldPin, newPin);
    if (!mounted) return;
    if (ok) {
      // Password has been changed: Synchronously refresh the password saved in Keystore and record the preference as password
      try {
        await VaultBiometricStore.save(newPin);
        await VaultBiometricStore.saveGuardPreferredUnlock('password');
      } catch (_) {}
      setState(() {
        _changingProgress = false;
        _message = l10n.ui_remote_guard_pin_changed;
      });
      // Pause briefly to allow the user to see the success prompt before returning.
      // (Changing the encryption will not affect the encrypted files, and there is no need to rebuild the outer safe page)
      await Future.delayed(const Duration(milliseconds: 1200));
      if (!mounted) return;
      Navigator.pop(context, newPin);
    } else {
      setState(() {
        _changingProgress = false;
        _isError = true;
        _message = l10n.ui_remote_guard_change_pin_failed;
      });
    }
  }

  /// Modify PIN: Enter the process of "Verify current PIN → Enter new PIN twice → Re-encrypt"
  void _startChangePin() {
    setState(() {
      _isChangingPin = true;
      _oldPinVerified = false;
      _oldPin = '';
      _isConfirmMode = false;
      _tempPin = '';
      _inputBuffer = '';
      _textController.clear();
      _isError = false;
      _showManage = false;
      _message = L10n.of(context).ui_remote_guard_enter_current_pin;
    });
  }

  @override
  void dispose() {
    _shakeController.dispose();
    _textController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    if (_checking) {
      return PopScope(
        canPop: widget.mode != RemoteGuardMode.appLock,
        child: const Scaffold(
          body: Center(child: CircularProgressIndicator()),
        ),
      );
    }

    return PopScope(
      canPop: widget.mode != RemoteGuardMode.appLock,
      child: Scaffold(
        body: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: isDark
                  ? [const Color(0xFF0F172A), const Color(0xFF1E293B), const Color(0xFF020617)]
                  : [theme.colorScheme.primaryContainer.withValues(alpha: 0.4), theme.colorScheme.surface, theme.colorScheme.surface],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: SafeArea(
            child: Column(
              children: [
                Align(
                  alignment: Alignment.topLeft,
                  child: (widget.mode == RemoteGuardMode.appLock || _changingProgress)
                      ? const SizedBox.shrink()
                      : Padding(
                          padding: const EdgeInsets.only(left: 12.0, top: 12.0),
                          child: IconButton(
                            icon: const Icon(Broken.arrow_left, size: 26),
                            onPressed: _onBackPressed,
                          ),
                        ),
                ),
                if (_changingProgress)
                  Expanded(child: _buildChangingProgress(theme))
                else if (_showManage && widget.mode == RemoteGuardMode.entry)
                  Expanded(child: _buildManagePanel(theme))
                else
                  Expanded(
                    child: _buildPinPad(
                      theme,
                      isDark,
                      titleOverride: widget.mode == RemoteGuardMode.appLock
                          ? L10n.of(context).ui_app_lock
                          : (_isChangingPin
                              ? L10n.of(context).ui_remote_guard_change_pin
                              : null),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ── Management panel (after entry mode verification is passed) ───────────────────────────────────

  Widget _buildManagePanel(ThemeData theme) {
    final l10n = L10n.of(context);
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
      children: [
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withValues(alpha: 0.12),
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: theme.colorScheme.primary.withValues(alpha: 0.08),
                blurRadius: 24,
                spreadRadius: 2,
              ),
            ],
          ),
          child: Icon(Broken.shield_tick, size: 48, color: theme.colorScheme.primary),
        ),
        const SizedBox(height: 16),
        Center(
          child: Text(
            l10n.ui_remote_guard,
            style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.bold),
          ),
        ),
        const SizedBox(height: 6),
        Center(
          child: Text(
            l10n.ui_remote_guard_desc,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13.5,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ),
        const SizedBox(height: 24),
        _buildSettingCard(
          theme,
          icon: Broken.unlock,
          title: l10n.ui_remote_guard_change_pin,
          subtitle: l10n.ui_remote_guard_pin_hint,
          onTap: _startChangePin,
        ),
      ],
    );
  }

  Widget _buildSettingCard(
    ThemeData theme, {
    required IconData icon,
    required String title,
    required String subtitle,
    Widget? trailing,
    VoidCallback? onTap,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: theme.colorScheme.outline.withValues(alpha: 0.12)),
      ),
      child: ListTile(
        onTap: onTap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        leading: Icon(icon, size: 24, color: theme.colorScheme.primary),
        title: Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
        subtitle: Text(
          subtitle,
          style: TextStyle(fontSize: 12.5, color: theme.colorScheme.onSurface.withValues(alpha: 0.55)),
        ),
        trailing: trailing,
      ),
    );
  }

  // ── Alphanumeric password input + fingerprint (refer to VaultLockScreen) ───────────────────────

  Widget _buildPinPad(ThemeData theme, bool isDark, {String? titleOverride}) {
    final l10n = L10n.of(context);
    final canSubmit = _inputBuffer.length >= 4;
    final confirmLabel = _isConfirmMode
        ? l10n.ui_confirm
        : (_isPinSet ? l10n.vault_unlock : l10n.vault_next);

    // Fingerprint button: Displayed when PIN has been set and credentials are enabled (hidden during the password change process when entering a new password)
    final showFingerprint = _biometricAvailable &&
        _biometricEnabled &&
        _isPinSet &&
        !(_isChangingPin && _oldPinVerified);

    return Column(
      children: [
        const Spacer(),
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withValues(alpha: 0.12),
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: theme.colorScheme.primary.withValues(alpha: 0.08),
                blurRadius: 24,
                spreadRadius: 2,
              ),
            ],
          ),
          child: Icon(Broken.lock, size: 48, color: theme.colorScheme.primary),
        ),
        const SizedBox(height: 20),
        Text(
          titleOverride ?? _screenTitle,
          style: theme.textTheme.headlineMedium?.copyWith(
            fontWeight: FontWeight.bold,
            letterSpacing: 0.5,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          _message,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 14.5,
            fontWeight: FontWeight.w600,
            color: _isError
                ? theme.colorScheme.error
                : theme.colorScheme.onSurface.withValues(alpha: 0.6),
          ),
        ),
        const SizedBox(height: 36),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 48.0),
          child: _ShakeWidget(
            controller: _shakeController,
            child: TextField(
              controller: _textController,
              onChanged: _onTextChanged,
              obscureText: true,
              keyboardType: TextInputType.visiblePassword,
              autocorrect: false,
              enableSuggestions: false,
              autofocus: !_willAutoBiometric,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 20, letterSpacing: 4, fontWeight: FontWeight.bold),
              decoration: InputDecoration(
                hintText: l10n.ui_remote_guard_pin_hint,
                hintStyle: TextStyle(
                  fontSize: 14,
                  letterSpacing: 0.3,
                  fontWeight: FontWeight.normal,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                ),
                hintMaxLines: 2,
                filled: true,
                fillColor: isDark ? Colors.white.withValues(alpha: 0.04) : Colors.black.withValues(alpha: 0.02),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(16),
                  borderSide: BorderSide.none,
                ),
                contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              ),
              onSubmitted: (_) {
                if (canSubmit) _submit();
              },
            ),
          ),
        ),
        const SizedBox(height: 20),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 48.0),
          child: SizedBox(
            width: double.infinity,
            height: 52,
            child: FilledButton(
              onPressed: canSubmit ? _submit : null,
              style: FilledButton.styleFrom(
                backgroundColor: theme.colorScheme.primary,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              ),
              child: Text(confirmLabel, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (showFingerprint)
          IconButton(
            onPressed: _onFingerprint,
            icon: Icon(Broken.finger_scan, size: 30, color: theme.colorScheme.primary),
            tooltip: _screenTitle,
          ),
        const Spacer(flex: 2),
      ],
    );
  }

  /// Return button: Cancel during the modification PIN process (non-re-encryption); exit the page
  /// directly in changePin mode, return to the management panel in entry mode, and close the page
  /// directly in other cases
  void _onBackPressed() {
    if (_isChangingPin && !_changingProgress) {
      if (widget.mode == RemoteGuardMode.changePin) {
        Navigator.pop(context, false);
        return;
      }
      setState(() {
        _isChangingPin = false;
        _oldPinVerified = false;
        _oldPin = '';
        _isConfirmMode = false;
        _tempPin = '';
        _inputBuffer = '';
        _textController.clear();
        _isError = false;
        _showManage = true;
        _message = L10n.of(context).ui_remote_guard_enter_pin;
      });
      return;
    }
    Navigator.pop(context, false);
  }

  /// Re-encryption progress prompt
  Widget _buildChangingProgress(ThemeData theme) {
    return Column(
      children: [
        const Spacer(),
        SizedBox(
          width: 56,
          height: 56,
          child: CircularProgressIndicator(
            strokeWidth: 4,
            color: theme.colorScheme.primary,
          ),
        ),
        const SizedBox(height: 24),
        Text(
          _message,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 14.5,
            fontWeight: FontWeight.w600,
            color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
          ),
        ),
        const Spacer(flex: 2),
      ],
    );
  }
}

// Shake Animation Component (Private: avoid naming conflict with public ShakeWidget of vault_lock_screen.dart)
class _ShakeWidget extends StatefulWidget {
  final Widget child;
  final AnimationController controller;

  const _ShakeWidget({
    required this.child,
    required this.controller,
  });

  @override
  State<_ShakeWidget> createState() => _ShakeWidgetState();
}

class _ShakeWidgetState extends State<_ShakeWidget> {
  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, child) {
        final sineValue = sin(3 * 2 * pi * widget.controller.value);
        return Transform.translate(
          offset: Offset(sineValue * 16.0, 0),
          child: child,
        );
      },
      child: widget.child,
    );
  }
}
