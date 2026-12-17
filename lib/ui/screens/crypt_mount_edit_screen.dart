import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/crypt/crypt_config.dart';
import '../../services/crypt/crypt_mount_service.dart';
import '../../services/crypt/crypt_profile.dart';
import '../../services/crypt/crypt_profile_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Encryption settings page: Create/edit "Encryption configuration file" (master password + salt).
///
/// This credential is the **only** key source for crypt encryption and decryption, and is
/// completely independent from the safe unlock password.
///
/// Two modes:
/// - [existingProfile]!= null → **Edit configuration file**: password/salting + all "key space parameters"
/// (File name encryption/directory name encryption/file name encoding/encrypted suffix) **Always read-only**, you can only change the name and
/// Change "Set as Default". These parameters determine the name of the ciphertext on the disk. Changes will invalidate existing ciphertext positioning by name**
/// (Same level as changing password), so it will be locked after creation;
/// - Otherwise → **Create a new configuration file** (fill in the unique "encrypted name" at the top, and the parameters can be set freely).
class CryptMountEditScreen extends StatefulWidget {
  final CryptProfile? existingProfile;

  const CryptMountEditScreen({super.key, this.existingProfile});

  @override
  State<CryptMountEditScreen> createState() => _CryptMountEditScreenState();
}

class _CryptMountEditScreenState extends State<CryptMountEditScreen> {
  final _formKey = GlobalKey<FormState>();
  late TextEditingController _nameController;
  late TextEditingController _passwordController;
  late TextEditingController _confirmPasswordController;
  late TextEditingController _saltController;
  late TextEditingController _suffixController;

  late FilenameEncryption _filenameEncryption;
  late bool _directoryNameEncryption;
  late FilenameEncoding _filenameEncoding;
  bool _showPassword = false;

  /// Existing files (used to exclude itself during name duplication checking)
  List<CryptProfile> _profiles = [];

  /// Edit file mode: Password/salt and **key space parameters** are locked and cannot be changed.
  ///
  /// - Change password/salt = change key ⇒ old ciphertext cannot be decrypted forever;
  /// - Change file name encryption/directory name encryption/file name encoding/encryption suffix = change "name space"
  /// ⇒ The existing ciphertext name on the disk can no longer be decoded into the plaintext name (the directory displays garbled names, and the decryption layer cannot find the entry.
  /// This is how the user's `/DCIM/Camera` becomes "just a bunch of garbled directories").
  /// Both are destructive at the same level, so they are locked together; if you need different parameters, please create a new configuration**.
  bool get _isProfileEdit => widget.existingProfile != null;

  /// New archive mode (not edit mount point)
  bool get _isProfileCreate => widget.existingProfile == null;

  /// Whether to set it as the default file when creating a new file
  late bool _setAsDefault;

  @override
  void initState() {
    super.initState();
    final profile = widget.existingProfile;

    _nameController = TextEditingController(text: profile?.name ?? '');
    _passwordController = TextEditingController(
      text: profile?.password ?? '',
    );
    _confirmPasswordController = TextEditingController(
      text: profile?.password ?? '',
    );
    _saltController = TextEditingController(
      text: profile?.salt ?? '',
    );
    _suffixController = TextEditingController(
      text: profile?.encryptedSuffix ?? '.bin',
    );
    _filenameEncryption =
        profile?.filenameEncryption ?? FilenameEncryption.standard;
    _directoryNameEncryption =
        profile?.directoryNameEncryption ?? true;
    _filenameEncoding =
        profile?.filenameEncoding ?? FilenameEncoding.base32;
    _setAsDefault = profile?.isActive ?? false;

    _loadProfiles();

    // When creating a new file, read the last saved password and salt from SharedPreferences (legacy compatible)
    if (profile == null) {
      _loadSavedCredentials();
    }
  }

  Future<void> _loadProfiles() async {
    final profiles = await CryptProfileService.instance.loadProfiles();
    if (!mounted) return;
    setState(() => _profiles = profiles);
  }

  /// Read the last saved password, salt, filename encoding and encryption suffix from
  /// SharedPreferences
  Future<void> _loadSavedCredentials() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedPassword = prefs.getString('crypt_last_password') ?? '';
      final savedSalt = prefs.getString('crypt_last_salt') ?? '';
      final savedEnc = prefs.getString('crypt_last_filename_encoding') ?? '';
      const suffixKey = 'crypt_last_encrypted_suffix';
      final hasSavedSuffix = prefs.containsKey(suffixKey);
      final savedSuffix = prefs.getString(suffixKey) ?? '';
      if (!mounted) return;
      // ⚠️ SetState must be used: This method is executed asynchronously in initState, when the first frame is built
      // The default base32/".bin" is still used. If the rebuild is not triggered, the drop-down box will always display the default value.
      // Users will think that "the saved Base64 is not effective".
      setState(() {
        if (savedPassword.isNotEmpty) {
          _passwordController.text = savedPassword;
          _confirmPasswordController.text = savedPassword;
        }
        if (savedSalt.isNotEmpty) {
          _saltController.text = savedSalt;
        }
        if (savedEnc.isNotEmpty) {
          _filenameEncoding = FilenameEncoding.values.firstWhere(
            (e) => e.name == savedEnc,
            orElse: () => FilenameEncoding.base32,
          );
        }
        // As long as suffix has been saved, the input box will be overwritten, allowing empty suffixes; if it has not been saved, the default.bin will be retained.
        if (hasSavedSuffix) {
          _suffixController.text = savedSuffix;
        }
      });
    } catch (_) {}
  }

  /// Save passwords, salts, filename encodings and encryption suffixes to SharedPreferences
  Future<void> _saveCredentials() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('crypt_last_password', _passwordController.text);
      await prefs.setString('crypt_last_salt', _saltController.text);
      await prefs.setString(
        'crypt_last_filename_encoding',
        _filenameEncoding.name,
      );
      await prefs.setString(
        'crypt_last_encrypted_suffix',
        _suffixController.text.trim(),
      );
    } catch (_) {}
  }

  @override
  void dispose() {
    _passwordController.dispose();
    _confirmPasswordController.dispose();
    _saltController.dispose();
    _suffixController.dispose();
    super.dispose();
  }

  String _getFilenameEncryptionLabel(FilenameEncryption mode) {
    final l10n = L10n.of(context);
    switch (mode) {
      case FilenameEncryption.off:
        return l10n.crypt_filename_enc_off;
      case FilenameEncryption.standard:
        return l10n.crypt_filename_enc_standard;
      case FilenameEncryption.obfuscate:
        return l10n.crypt_filename_enc_obfuscate;
    }
  }

  String _getFilenameEncodingLabel(FilenameEncoding enc) {
    final l10n = L10n.of(context);
    switch (enc) {
      case FilenameEncoding.base64:
        return l10n.crypt_filename_enc_base64;
      case FilenameEncoding.base32:
        return l10n.crypt_filename_enc_base32;
      case FilenameEncoding.base32768:
        return l10n.crypt_filename_enc_base32768;
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;

    final password = _passwordController.text;

    // Save passwords and salts to SharedPreferences for easy use next time (legacy compatible)
    await _saveCredentials();

    final profile = widget.existingProfile;

    if (profile != null) {
      // Edit file: name/encoding parameters can be changed, password and salt ** are forced to use the original values **
      // (Change the key = the existing ciphertext is permanently undecipherable, and the UI has been locked for input. Let’s go over it again).
      final updated = profile.copyWith(
        name: _nameController.text.trim(),
        password: profile.password,
        salt: profile.salt,
        filenameEncryption: _filenameEncryption,
        directoryNameEncryption: _directoryNameEncryption,
        filenameEncoding: _filenameEncoding,
        encryptedSuffix: _suffixController.text.trim(),
      );
      await CryptProfileService.instance.addOrUpdate(updated);
      if (_setAsDefault) {
        await CryptProfileService.instance.setActive(updated.id);
      }
    } else {
      // Create a new configuration file: persist to secure storage (Android Keystore)
      final created = CryptProfile(
        id: CryptProfile.newId(),
        name: _nameController.text.trim(),
        password: password,
        salt: _saltController.text.trim().isEmpty
            ? null
            : _saltController.text.trim(),
        filenameEncryption: _filenameEncryption,
        directoryNameEncryption: _directoryNameEncryption,
        filenameEncoding: _filenameEncoding,
        encryptedSuffix: _suffixController.text.trim(),
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
        isActive: _setAsDefault,
      );
      await CryptProfileService.instance.addOrUpdate(created);
      if (_setAsDefault) {
        await CryptProfileService.instance.setActive(created.id);
      }
      // Easily clean up the "machine root directory" mount points left over from history to avoid misconfiguration and locking up the browsing page.
      await _removeLegacyRootMounts();
    }

    if (mounted) {
      // Master password/mount point configuration has changed: Immediately let the browser rebuild the mount point cache and reload the current directory,
      // Otherwise, the browsing page will still enumerate according to the old configuration → the encrypted directory will display the ciphertext name.
      try {
        context.read<FileManagerProvider>().refreshCryptMountPoints();
      } catch (_) {}
      Navigator.pop(context, true);
    }
  }

  /// Remove the historical "machine root directory" level mount point (wrong configuration)
  Future<void> _removeLegacyRootMounts() async {
    try {
      final mounts = await CryptMountService.loadMountPoints();
      var changed = false;
      mounts.removeWhere((m) {
        final isRoot = CryptMountService.isStorageRootPath(m.physicalPath);
        if (isRoot) changed = true;
        return isRoot;
      });
      if (changed) await CryptMountService.saveMountPoints(mounts);
    } catch (_) {}
  }

  /// Unified input box appearance: rounded corners, light fill + thin stroke, consistent with the
  /// card style on the homepage of the safe
  InputDecoration _fieldDecoration({
    required ThemeData theme,
    required bool isDark,
    required IconData icon,
    String? hint,
    Widget? suffix,
  }) {
    final radius = BorderRadius.circular(12);
    OutlineInputBorder border(Color color, double width) => OutlineInputBorder(
      borderRadius: radius,
      borderSide: BorderSide(color: color, width: width),
    );

    return InputDecoration(
      hintText: hint,
      prefixIcon: Icon(
        icon,
        size: 20,
        color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
      ),
      suffixIcon: suffix,
      filled: true,
      fillColor: isDark
          ? Colors.white.withValues(alpha: 0.03)
          : Colors.black.withValues(alpha: 0.02),
      border: border(theme.colorScheme.outline.withValues(alpha: 0.18), 1),
      enabledBorder: border(theme.colorScheme.outline.withValues(alpha: 0.18), 1),
      focusedBorder: border(theme.colorScheme.primary, 1.5),
      errorBorder: border(theme.colorScheme.error.withValues(alpha: 0.6), 1),
      focusedErrorBorder: border(theme.colorScheme.error, 1.5),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final l10n = L10n.of(context);

    // The background maintains the same gradient as the homepage of the safe (the transparent Scaffold is overlaid on the gradient container,
    // Let the AppBar also show the gradient to avoid an abrupt solid color boundary at the top).
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: isDark
              ? [
                  const Color(0xFF0B0F19),
                  const Color(0xFF111827),
                  const Color(0xFF030712),
                ]
              : [
                  theme.colorScheme.primaryContainer.withValues(alpha: 0.3),
                  theme.colorScheme.surface,
                  theme.colorScheme.surface,
                ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          elevation: 0,
          title: Text(
            _isProfileEdit
                ? l10n.crypt_profile_title_edit
                : (_isProfileCreate
                    ? l10n.crypt_profile_title_new
                    : l10n.crypt_set_master_password),
          ),
        ),
        body: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
            children: [
              // Top instruction card: The same style as the reminder card on the home page of the safe
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primary.withValues(alpha:
                    isDark ? 0.12 : 0.07,
                  ),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.info_outline_rounded,
                      size: 18,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        l10n.crypt_master_banner,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.45,
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.75),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),

              // Encrypted name (unique identification of the configuration file)
              _buildLabel(l10n.crypt_profile_name, theme),
              TextFormField(
                controller: _nameController,
                enabled: true,
                decoration: _fieldDecoration(
                  theme: theme,
                  isDark: isDark,
                  icon: Icons.badge_outlined,
                  hint: l10n.crypt_profile_name_hint,
                ),
                validator: (value) {
                  final name = value?.trim() ?? '';
                  if (name.isEmpty) {
                    return l10n.crypt_profile_name_required;
                  }
                  if (CryptProfileService.nameExistsIn(
                    _profiles,
                    name,
                    exceptId: widget.existingProfile?.id,
                  )) {
                    return l10n.crypt_profile_name_duplicate;
                  }
                  return null;
                },
              ),
              const SizedBox(height: 16),

              // password
              _buildLabel(l10n.crypt_field_password, theme),
              TextFormField(
                controller: _passwordController,
                obscureText: !_showPassword,
                readOnly: _isProfileEdit,
                decoration: _fieldDecoration(
                  theme: theme,
                  isDark: isDark,
                  icon: Icons.lock_outline_rounded,
                  suffix: _isProfileEdit
                      ? Icon(
                          Icons.lock_outline,
                          size: 18,
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                        )
                      : IconButton(
                          icon: Icon(
                            _showPassword
                                ? Icons.visibility_off_outlined
                                : Icons.visibility_outlined,
                            size: 20,
                          ),
                          onPressed: () =>
                              setState(() => _showPassword = !_showPassword),
                        ),
                ),
                validator: (value) {
                  if (value == null || value.isEmpty) {
                    return l10n.crypt_error_password_required;
                  }
                  if (value.length < 4) {
                    return l10n.crypt_error_password_short;
                  }
                  return null;
                },
              ),
              const SizedBox(height: 16),

              // Confirm password (no need to confirm again when editing files)
              if (!_isProfileEdit) ...[
                _buildLabel(l10n.crypt_field_confirm_password, theme),
                TextFormField(
                  controller: _confirmPasswordController,
                  obscureText: !_showPassword,
                  decoration: _fieldDecoration(
                    theme: theme,
                    isDark: isDark,
                    icon: Icons.lock_outline_rounded,
                  ),
                  validator: (value) {
                    if (value != _passwordController.text) {
                      return l10n.crypt_error_password_mismatch;
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 16),
              ],

              // With salt
              _buildLabel(l10n.crypt_field_salt, theme),
              TextField(
                controller: _saltController,
                readOnly: _isProfileEdit,
                decoration: _fieldDecoration(
                  theme: theme,
                  isDark: isDark,
                  icon: Icons.shield_outlined,
                  hint: _isProfileEdit
                      ? l10n.crypt_profile_credential_locked
                      : l10n.crypt_field_salt_hint,
                ),
              ),
              if (_isProfileEdit) ...[
                const SizedBox(height: 6),
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Text(
                    l10n.crypt_profile_credential_locked_desc,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 16),

              // encryption suffix
              _buildLabel(l10n.crypt_field_suffix, theme),
              TextField(
                controller: _suffixController,
                // Locking when editing a profile (see _isProfileEdit comment): the suffix determines the ciphertext name on disk
                // At the end, the changes will make the existing ciphertext no longer consistent.
                enabled: !_isProfileEdit,
                decoration: _fieldDecoration(
                  theme: theme,
                  isDark: isDark,
                  icon: Icons.extension_outlined,
                ),
              ),
              const SizedBox(height: 16),

              // File name encryption (drop-down selection)
              _buildLabel(l10n.crypt_field_filename_enc, theme),
              DropdownButtonFormField<FilenameEncryption>(
                value: _filenameEncryption,
                isExpanded: true,
                decoration: _fieldDecoration(
                  theme: theme,
                  isDark: isDark,
                  icon: Icons.vpn_key_outlined,
                ),
                items: FilenameEncryption.values.map((mode) {
                  return DropdownMenuItem<FilenameEncryption>(
                    value: mode,
                    child: Text(_getFilenameEncryptionLabel(mode)),
                  );
                }).toList(),
                onChanged: _isProfileEdit
                    ? null
                    : (value) {
                        if (value != null) {
                          setState(() => _filenameEncryption = value);
                        }
                      },
              ),
              const SizedBox(height: 16),

              // Folder name encryption (drop-down selection)
              _buildLabel(l10n.crypt_field_dirname_enc, theme),
              DropdownButtonFormField<bool>(
                value: _directoryNameEncryption,
                isExpanded: true,
                decoration: _fieldDecoration(
                  theme: theme,
                  isDark: isDark,
                  icon: Icons.folder_copy_outlined,
                ),
                items: [
                  DropdownMenuItem<bool>(
                    value: true,
                    child: Text(l10n.crypt_dirname_enc_yes),
                  ),
                  DropdownMenuItem<bool>(
                    value: false,
                    child: Text(l10n.crypt_dirname_enc_no),
                  ),
                ],
                // ⚠️ This switch cannot be changed in particular: after it is turned off, decryptDirName degenerates into an identity function.
                // Encrypted directory names can no longer be decrypted into plain text (and will distort the overall determination of "whether it is encrypted").
                onChanged: _isProfileEdit
                    ? null
                    : (value) {
                        if (value != null) {
                          setState(() => _directoryNameEncryption = value);
                        }
                      },
              ),
              const SizedBox(height: 16),

              // Filename encoding (drop-down selection)
              _buildLabel(l10n.crypt_field_filename_encoding, theme),
              DropdownButtonFormField<FilenameEncoding>(
                value: _filenameEncoding,
                isExpanded: true,
                decoration: _fieldDecoration(
                  theme: theme,
                  isDark: isDark,
                  icon: Icons.code_outlined,
                ),
                items: FilenameEncoding.values.map((enc) {
                  return DropdownMenuItem<FilenameEncoding>(
                    value: enc,
                    child: Text(_getFilenameEncodingLabel(enc)),
                  );
                }).toList(),
                onChanged: _isProfileEdit
                    ? null
                    : (value) {
                        if (value != null) {
                          setState(() => _filenameEncoding = value);
                        }
                      },
              ),

              // Edit mode: Explain why these parameters are locked (see the comments of _isProfileEdit for details)
              if (_isProfileEdit) ...[
                const SizedBox(height: 12),
                _buildLockedParamsHint(theme),
              ],
              // Set as default file
              ...[
                const SizedBox(height: 4),
                Container(
                  decoration: BoxDecoration(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.03)
                        : Colors.black.withValues(alpha: 0.02),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: theme.colorScheme.outline.withValues(alpha: 0.18),
                    ),
                  ),
                  child: SwitchListTile(
                    value: _setAsDefault,
                    onChanged: (v) => setState(() => _setAsDefault = v),
                    title: Text(
                      l10n.crypt_profile_set_default,
                      style: const TextStyle(fontSize: 14),
                    ),
                    subtitle: Text(
                      l10n.crypt_profile_set_default_desc,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: theme.colorScheme.onSurface.withValues(alpha: 0.55),
                      ),
                    ),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 14),
                  ),
                ),
              ],
              const SizedBox(height: 26),

              // Save button: consistent with the main button style on the safe unlock page
              SizedBox(
                width: double.infinity,
                height: 52,
                child: FilledButton.icon(
                  onPressed: _save,
                  icon: const Icon(Icons.check_rounded, size: 20),
                  label: Text(l10n.ui_save),
                  style: FilledButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                    textStyle: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 15,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// The description bar of the "Key Space Parameters" lock in edit mode.
  ///
  /// Why not make it "changeable + double confirmation": these parameters are at the same level as
  /// the password - no error will be reported if the change is made, it will only silently turn the
  /// existing ciphertext into an unreadable garbled name** (this is exactly what users encountered:
  /// after changing the "encrypted directory name" to "unencrypted directory name", `/DCIM/Camera`
  /// can no longer decode the plaintext name). Given a dialog saying "Are you sure you want to
  /// change it?", most people will still click OK; locking it + clearly informing "create a new
  /// configuration if you need different parameters" is the truly safe approach.
  Widget _buildLockedParamsHint(ThemeData theme) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: Colors.amber.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.amber.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.lock_outline_rounded,
            size: 16,
            color: Colors.amber.shade800,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              L10n.of(context).crypt_params_locked_hint,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.45,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.75),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLabel(String label, ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8),
      child: Text(
        label,
        style: theme.textTheme.titleSmall?.copyWith(
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
