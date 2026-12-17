import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../services/vault_service.dart';
import '../../services/vault_biometric_store.dart';
import '../../services/biometric_auth_helper.dart';
import '../../services/preferences_service.dart';
import 'vault_explorer_screen.dart';
import 'security_settings_screen.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

class VaultLockScreen extends StatefulWidget {
  const VaultLockScreen({super.key});

  @override
  State<VaultLockScreen> createState() => _VaultLockScreenState();
}

class _VaultLockScreenState extends State<VaultLockScreen> {
  bool _isPasswordSet = false;
  bool _checkingPasswordStatus = true;

  // Password input: system input method (TextField), letters/numbers/symbols are allowed, no custom keyboard is used anymore
  String _inputBuffer = '';
  String _message = '';
  bool _isError = false;
  final TextEditingController _textController = TextEditingController();

  // Biometrics
  bool _biometricAvailable = false;
  bool _biometricEnabled = false;

  // Fingerprint verification will pop up automatically (avoid popping up the system keyboard at the same time)
  bool _willAutoBiometric = false;

  @override
  void initState() {
    super.initState();
    _initAll();
  }

  @override
  void dispose() {
    _textController.dispose();
    super.dispose();
  }

  /// One-time initialization: password status → biometric status → preferred mode, and the
  /// fingerprint will automatically pop up first during the unlocking process.
  Future<void> _initAll() async {
    // Safe switch: Prompt and return when turned off, needs to be turned on in Settings-Security Settings
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool('vault_enabled') ?? true)) {
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(L10n.of(context).msgbb590f19),
          content: Text(L10n.of(context).vault_disabled_hint),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(L10n.of(context).ui_confirm),
            ),
          ],
        ),
      );
      if (mounted) Navigator.pop(context);
      return;
    }
    final isSet = await VaultService.isPasswordSet();
    // Old version upgrade users: old encrypted data exists but no access credentials → Guide to reset the unlock password.
    // Access control and encryption are completely decoupled, and resetting will not affect any encrypted files.
    final needsReset = !isSet && await VaultService.needsUnlockPasswordReset();
    if (!mounted) return;
    final available = <BiometricType>[];
    bool enabled = false;
    try {
      available.addAll(await BiometricAuthHelper.auth.getAvailableBiometrics());
      enabled = (await VaultBiometricStore.hasCredential()) &&
          PreferencesService.getBiometricUnlockEnabled();
    } catch (_) {
      // Device does not support biometrics: silent downgrade to manual input
    }
    final preferred = await VaultBiometricStore.readPreferredUnlock();
    if (!mounted) return;
    // Password has been set + fingerprint enabled + fingerprint preference → biometric recognition will be automatically triggered upon entering the page
    final willAutoBiometric =
        isSet && available.isNotEmpty && enabled && preferred == 'biometric';
    setState(() {
      _isPasswordSet = isSet;
      _checkingPasswordStatus = false;
      _biometricAvailable = available.isNotEmpty;
      _biometricEnabled = enabled;
      _willAutoBiometric = willAutoBiometric;
      _message = isSet
          ? L10n.of(context).vault_enter_password
          : (needsReset
              ? 'The vault has been upgraded. Please reset your password in Security Settings first (encrypted files are not affected).'
              : L10n.of(context).vault_go_security_settings);
    });

    if (willAutoBiometric) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _onFingerprint();
      });
    }
  }

  void _onTextChanged(String value) {
    // Alphanumeric passwords are limited to 64 characters and line breaks are removed.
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

  /// Submit current input (unlock, or jump to security settings if no password is configured).
  Future<void> _submit() async {
    final pw = _inputBuffer;

    if (!_isPasswordSet) {
      // No password configured: jump to the security settings page to configure
      await _goToSecuritySettings();
      return;
    }

    if (pw.length < 4) {
      _showError(L10n.of(context).vault_min_length);
      return;
    }

    // Unlocking process
    final success = await VaultService.verifyPassword(pw);
    if (success) {
      HapticFeedback.mediumImpact();
      // The user uses a password to unlock this time → remember the preference as password
      try {
        await VaultBiometricStore.savePreferredUnlock('password');
      } catch (_) {}
      _unlockWallet();
    } else {
      _showError(L10n.of(context).vault_incorrect_password);
    }
  }

  Future<void> _onFingerprint() async {
    try {
      final did = await BiometricAuthHelper.authenticate(
        context,
        scenario: BiometricScenario.vault,
      );
      if (!did) return;
      final pw = await VaultBiometricStore.read();
      if (pw != null && await VaultService.verifyPassword(pw)) {
        HapticFeedback.mediumImpact();
        // The user uses fingerprint to unlock this time → remember the preference is fingerprint
        try {
          await VaultBiometricStore.savePreferredUnlock('biometric');
        } catch (_) {}
        _unlockWallet();
      } else {
        // Storage credentials exception, fallback to manual input
        _showError(L10n.of(context).vault_incorrect_password);
      }
    } catch (_) {
      _showError(L10n.of(context).vault_fingerprint_failed);
    }
  }

  /// Jump to the security settings page to configure the password, and refresh the status after
  /// returning.
  Future<void> _goToSecuritySettings() async {
    if (!mounted) return;
    await SecuritySettingsScreen.show(context);
    if (!mounted) return;
    // Refresh password status and messages after configuration is completed
    setState(() {
      _checkingPasswordStatus = true;
      _isPasswordSet = false;
      _message = '';
    });
    await _initAll();
  }

  /// Enter the safe
  ///
  /// ⚠️ No longer transmit the unlocking password to the safe page: the master password in
  /// "Encryption Settings" is always used for encryption and decryption. The unlocking password is
  /// only used for this access control. The two are completely decoupled (changing the access
  /// control password will not affect any encrypted files).
  void _unlockWallet() {
    // Record that this session has been unlocked: subsequent "open/rename/copy/move/delete/paste" etc.
    // The operation of accessing encrypted files will no longer repeat the dialog verification (this status will be invalid after restarting the application).
    VaultService.markSessionUnlocked();
    Navigator.pushReplacement(
      context,
      PageRouteBuilder(
        transitionDuration: const Duration(milliseconds: 400),
        pageBuilder: (context, animation, secondaryAnimation) => const VaultExplorerScreen(),
        transitionsBuilder: (context, animation, secondaryAnimation, child) {
          return FadeTransition(
            opacity: animation,
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.95, end: 1.0).animate(CurvedAnimation(parent: animation, curve: Curves.easeOutCubic)),
              child: child,
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final l10n = L10n.of(context);

    if (_checkingPasswordStatus) {
      return const Scaffold(
        body: Center(
          child: CircularProgressIndicator(),
        ),
      );
    }

    final canSubmit = _inputBuffer.length >= 4;
    final confirmLabel = !_isPasswordSet
        ? l10n.vault_go_security_settings
        : l10n.vault_unlock;

    return Scaffold(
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
                child: Padding(
                  padding: const EdgeInsets.only(left: 12.0, top: 12.0),
                  child: IconButton(
                    icon: const Icon(Broken.arrow_left, size: 26),
                    onPressed: () => Navigator.pop(context),
                  ),
                ),
              ),
              const Spacer(),

              Column(
                mainAxisSize: MainAxisSize.min,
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
                    child: Icon(
                      Broken.lock,
                      size: 48,
                      color: theme.colorScheme.primary,
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    l10n.msgbb590f19,
                    style: theme.textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                      letterSpacing: 0.5,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _message,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: _isError
                          ? theme.colorScheme.error
                          : theme.colorScheme.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 28),

              // Password input box (system input method, supports letters, numbers or symbols; hidden when no password is configured)
              if (_isPasswordSet)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 48.0),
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
                      hintText: l10n.vault_pwd_alphanumeric,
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
                  ),
                ),

              const SizedBox(height: 28),

              // Main action button
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 48.0),
                child: SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: FilledButton(
                    onPressed: _isPasswordSet ? (canSubmit ? _submit : null) : _goToSecuritySettings,
                    style: FilledButton.styleFrom(
                      backgroundColor: theme.colorScheme.primary,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    ),
                    child: Text(confirmLabel, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                  ),
                ),
              ),

              const SizedBox(height: 12),

              // Fingerprint unlocking (shown only when unlocking process and credentials are enabled)
              if (_isPasswordSet && _biometricAvailable && _biometricEnabled)
                IconButton(
                  onPressed: _onFingerprint,
                  icon: Icon(Broken.finger_scan, size: 30, color: theme.colorScheme.primary),
                  tooltip: l10n.vault_fingerprint,
                ),

              const Spacer(flex: 2),
            ],
          ),
        ),
      ),
    );
  }
}
