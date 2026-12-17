import 'package:path/path.dart' as p;
import 'package:flutter/material.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../screens/internal_file_picker_screen.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

class ExtractArchiveResult {
  final String destinationDir;
  final String? password;

  ExtractArchiveResult({required this.destinationDir, this.password});
}

class ExtractArchiveDialog extends StatefulWidget {
  final String archiveName;

  /// Directory path where the compressed package is located (default value for decompression
  /// target).
  final String archiveDir;

  /// The full path of the compressed package file (used first, when provided together with
  /// archiveDir, the parent directory of the path shall prevail).
  final String? archivePath;

  /// The compressed package encryption has been pre-checked: decompression is not allowed to start
  /// without filling in the password (otherwise, a 0-byte file will be decoded).
  final bool passwordRequired;

  /// The last decompression failed due to incorrect password: a red error prompt is given directly
  /// and the password box is focused.
  final bool passwordRejected;

  /// Backfill passwords (e.g. allow the user to change their last entry).
  final String? initialPassword;

  const ExtractArchiveDialog({
    super.key,
    required this.archiveName,
    required this.archiveDir,
    this.archivePath,
    this.passwordRequired = false,
    this.passwordRejected = false,
    this.initialPassword,
  });

  static Future<ExtractArchiveResult?> show(
    BuildContext context, {
    required String archiveName,
    required String archiveDir,
    String? archivePath,
    bool passwordRequired = false,
    bool passwordRejected = false,
    String? initialPassword,
  }) {
    return showDialog<ExtractArchiveResult>(
      context: context,
      builder: (_) => ExtractArchiveDialog(
        archiveName: archiveName,
        archiveDir: archiveDir,
        archivePath: archivePath,
        passwordRequired: passwordRequired,
        passwordRejected: passwordRejected,
        initialPassword: initialPassword,
      ),
    );
  }

  @override
  State<ExtractArchiveDialog> createState() => _ExtractArchiveDialogState();
}

class _ExtractArchiveDialogState extends State<ExtractArchiveDialog> {
  late TextEditingController _passwordController;
  late String _destDir;
  bool _obscurePassword = true;

  /// Immediate password-related errors (red prompt), null means no error.
  String? _passwordError;

  @override
  void initState() {
    super.initState();
    _passwordController =
        TextEditingController(text: widget.initialPassword ?? '');
    // The default decompression target = the location of the compressed package (when archivePath has a value, its parent directory will be used first, otherwise archiveDir will be used)
    _destDir = widget.archivePath != null && widget.archivePath!.isNotEmpty
        ? p.dirname(widget.archivePath!)
        : widget.archiveDir;
    if (widget.passwordRejected) {
      _obscurePassword = false;
    }
  }

  @override
  void dispose() {
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _pickDirectory() async {
    final result = await InternalFilePickerScreen.show(
      context,
      rootPath: _destDir.startsWith('/') ? _destDir : '/storage/emulated/0',
      pickDirectory: true,
    );
    if (result != null && result.isNotEmpty && mounted) {
      setState(() {
        _destDir = result.first;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final msgExtractTo = l10n.msg_extract_to;
    final msgExtractTargetFolder = l10n.msg_extract_target_folder;
    final msgHintPassword = l10n.msgff69affd;
    final msgCancel = l10n.ui_cancel;
    final msgExtract = l10n.ui_extract;
    final msgBrowse = l10n.ui_browse;

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      backgroundColor: theme.colorScheme.surface,
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.secondary.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(Broken.archive, color: theme.colorScheme.secondary, size: 24),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          msgExtractTo,
                          style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
                        ),
                        Text(
                          widget.archiveName,
                          style: theme.textTheme.bodySmall?.copyWith(color: theme.textTheme.bodySmall?.color?.withValues(alpha: 0.6)),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 24),

              // Decompression target path (current path + custom path combined into one line: the currently selected path is displayed on the left, and the icon on the right is browsed and modified)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45)),
                ),
                child: Row(
                  children: [
                    Icon(Broken.folder_2, color: theme.colorScheme.primary, size: 22),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            msgExtractTargetFolder,
                            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurface.withValues(alpha: 0.55)),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _destDir,
                            style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600, color: theme.colorScheme.onSurface),
                            // The target path is displayed completely without truncation: long paths on low-resolution screens are automatically folded.
                            // It is convenient for users to confirm the decompression location (issue feedback: the path is truncated).
                            softWrap: true,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      onPressed: _pickDirectory,
                      tooltip: msgBrowse,
                      style: IconButton.styleFrom(
                        backgroundColor: theme.colorScheme.primary.withValues(alpha: 0.08),
                        padding: const EdgeInsets.all(10),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      icon: Icon(Broken.folder_open, color: theme.colorScheme.primary, size: 20),
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 16),

              // Password
              TextField(
                controller: _passwordController,
                obscureText: _obscurePassword,
                autofocus: widget.passwordRequired || widget.passwordRejected,
                decoration: InputDecoration(
                  labelText: msgHintPassword,
                  errorText: _passwordError ??
                      (widget.passwordRejected
                          ? l10n.msg_archive_password_invalid
                          : null),
                  helperText: widget.passwordRequired && !widget.passwordRejected
                      ? l10n.msg_archive_password_required
                      : null,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  prefixIcon: const Icon(Broken.lock),
                  suffixIcon: IconButton(
                    icon: Icon(_obscurePassword ? Broken.eye_slash : Broken.eye),
                    onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                  ),
                ),
              ),

              const SizedBox(height: 24),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: Text(msgCancel),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    onPressed: () {
                      final dest = _destDir.trim();
                      if (dest.isEmpty) return;
                      final pw = _passwordController.text;
                      // The encrypted package is known but the password is not filled in: prompt in place, do not decompress with an empty password
                      // (That would unpack a bunch of 0-byte files, like a corrupted archive).
                      if (widget.passwordRequired && pw.isEmpty) {
                        setState(() {
                          _passwordError = l10n.msg_archive_password_required;
                        });
                        return;
                      }

                      Navigator.pop(
                        context,
                        ExtractArchiveResult(
                          destinationDir: dest,
                          password: pw.isNotEmpty ? pw : null,
                        ),
                      );
                    },
                    child: Text(msgExtract),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
