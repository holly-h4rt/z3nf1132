import 'dart:io';

import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../../models/file_item_model.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/crypt/vault_crypt_service.dart';
import '../../ui/screens/crypt_mount_edit_screen.dart';
import '../../ui/screens/internal_file_picker_screen.dart';
import '../../ui/screens/vault_session_unlock_dialog.dart';
import 'encryption_mode_bottom_sheet.dart';
import 'crypt_progress_dialog.dart';

/// The common logic of batch encryption and decryption operations is shared by multi-select menus
/// (long press bottom dialog/bottom action bar).
class BulkCryptActions {
  const BulkCryptActions._();

  /// Confirm that the master password has been configured in "Encryption Settings"; if not
  /// configured, you will be directed to set it up.
  static Future<bool> ensureMasterPassword(BuildContext context) async {
    if (await VaultCryptService.instance.hasMasterPassword()) return true;
    if (!context.mounted) return false;
    final l10n = L10n.of(context);
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.crypt_need_master_title),
        content: Text(l10n.crypt_need_master_body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.ui_cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.vault_go_set_password),
          ),
        ],
      ),
    );
    if (go != true || !context.mounted) return false;
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const CryptMountEditScreen()),
    );
    return VaultCryptService.instance.hasMasterPassword();
  }

  /// The "Inplace Encryption/Sandbox Encryption" selection bottom panel pops up and returns
  /// 'inplace' / 'sandbox' or null.
  static Future<String?> promptEncryptionMode(BuildContext context) async {
    return EncryptionModeBottomSheet.show(context);
  }

  /// Performs bulk encryption on [provider]'s currently selected local unencrypted items.
  /// Encryption is a "protection direction" operation and does not require a safe session gate (the
  /// gate only guards the plaintext exit: decrypt/preview/export); the master password check must
  /// be retained - that is the key that actually performs encryption.
  static Future<void> encryptSelected(
    BuildContext context,
    FileManagerProvider provider,
  ) async {
    if (!await ensureMasterPassword(context)) return;
    if (!context.mounted) return;
    final l10n = L10n.of(context);
    final selectedPaths = provider.selectedPaths.toList();
    if (selectedPaths.isEmpty) return;

    final mode = await promptEncryptionMode(context);
    if (mode == null || !context.mounted) return;

    final ctl = CryptProgressController();
    if (context.mounted) {
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (_) => ValueListenableBuilder<CryptProgressData?>(
          valueListenable: ctl.notifier,
          builder: (_, v, __) => CryptProgressDialog(
            message: l10n.vault_encrypting,
            progress: v,
          ),
        ),
      );
    }

    int success = 0;
    int failed = 0;
    Object? lastError;
    try {
      for (int i = 0; i < selectedPaths.length; i++) {
        final path = selectedPaths[i];
        if (provider.currIsRemote || path.startsWith('remote://')) {
          failed++;
          continue;
        }
        // File counter ("3/10"): Displayed according to "selected item" during batch multi-selection.
        ctl.setCounter(i + 1, selectedPaths.length);
        try {
          if (mode == 'inplace') {
            await VaultCryptService.instance.encryptInPlace(
              sourcePath: path,
              onProgress: (done, total) =>
                  ctl.setOverall((i + done / total) / selectedPaths.length),
              onFileProgress: ctl.onFile,
            );
          } else {
            await VaultCryptService.instance.encryptToSandbox(
              sourcePath: path,
              onProgress: (done, total) =>
                  ctl.setOverall((i + done / total) / selectedPaths.length),
              onFileProgress: ctl.onFile,
            );
          }
          success++;
        } catch (e) {
          failed++;
          lastError = e;
        }
      }
      if (context.mounted) {
        Navigator.pop(context);
        await provider.refreshCryptMountPoints();
        await provider.loadDirectory(provider.activeTab.currentPath);
        final msg = failed == 0
            ? l10n.vault_encrypt_done
            : (lastError != null
                ? l10n.vault_encrypt_failed(lastError.toString())
                : l10n.vault_encrypt_partial(success, failed));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
        );
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.vault_encrypt_failed(e.toString())),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      ctl.dispose();
    }
  }

  /// Performs batch in-place decryption of [provider] currently selected local encrypted items.
  /// Vault session gates and master password checks are included.
  static Future<void> decryptSelected(
    BuildContext context,
    FileManagerProvider provider,
  ) async {
    if (!await requireVaultSessionUnlock(context)) return;
    if (!await ensureMasterPassword(context)) return;
    if (!context.mounted) return;
    final l10n = L10n.of(context);
    final selectedPaths = provider.selectedPaths.toList();
    final encryptedPaths = selectedPaths.where((p) {
      final model = provider.currentFiles.firstWhere(
        (f) => f.path == p,
        orElse: () => FileItemModel(
          entity: File(p),
          name: p,
          path: p,
          isDirectory: Directory(p).existsSync(),
          size: 0,
          modified: DateTime.now(),
        ),
      );
      return model.isEncrypted;
    }).toList();

    if (encryptedPaths.isEmpty) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.vault_no_encrypted_selected),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.vault_decrypt_confirm_title),
        content: Text(
          l10n.vault_decrypt_confirm_multi_desc(encryptedPaths.length),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.ui_cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.ui_confirm),
          ),
        ],
      ),
    );
    if (confirm != true || !context.mounted) return;

    final ctl = CryptProgressController();
    if (context.mounted) {
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (_) => ValueListenableBuilder<CryptProgressData?>(
          valueListenable: ctl.notifier,
          builder: (_, v, __) => CryptProgressDialog(
            message: l10n.vault_decrypting,
            progress: v,
          ),
        ),
      );
    }

    int success = 0;
    int failed = 0;
    Object? lastError;
    try {
      for (int i = 0; i < encryptedPaths.length; i++) {
        final path = encryptedPaths[i];
        // File counter ("3/10"): Displayed according to "selected item" during batch multi-selection.
        ctl.setCounter(i + 1, encryptedPaths.length);
        try {
          await VaultCryptService.instance.decryptInPlace(
            encryptedPath: path,
            onProgress: (done, total) =>
                ctl.setOverall((i + done / total) / encryptedPaths.length),
            onFileProgress: ctl.onFile,
          );
          success++;
        } catch (e) {
          failed++;
          lastError = e;
        }
      }
      if (context.mounted) {
        Navigator.pop(context);
        await provider.refreshCryptMountPoints();
        await provider.loadDirectory(provider.activeTab.currentPath);
        final msg = failed == 0
            ? l10n.vault_decrypt_success
            : (lastError != null
                ? l10n.vault_decrypt_failed(lastError.toString())
                : l10n.vault_decrypt_partial(success, failed));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
        );
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.vault_decrypt_failed(e.toString())),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      ctl.dispose();
    }
  }

  /// Remote encryption directory (cryptremote://): Select a local file, encrypt it and upload it to
  /// the current remote directory.
  ///
  /// The ciphertext only exists in the backend, and there is no local residue; the file name and
  /// content are encrypted according to the encryption configuration of the current mount point.
  /// Encryption is a "protection direction" operation, but the safe session gate
  /// (`encryptUploadToRemoteCrypt` does not have a gate, the comment is revised as required on
  /// 2026-10-02).
  static Future<void> encryptUploadRemoteCrypt(
    BuildContext context,
    FileManagerProvider provider,
  ) async {
    final l10n = L10n.of(context);
    final rootPath =
        provider.rootPath.isNotEmpty ? provider.rootPath : '/storage/emulated/0';
    final localPaths =
        await InternalFilePickerScreen.show(context, rootPath: rootPath);
    if (localPaths == null || localPaths.isEmpty || !context.mounted) return;

    await _runRemoteCryptOp(
      context,
      message: l10n.vault_encrypt_uploading,
      doneMessage: l10n.vault_encrypt_upload_done,
      failedLabel: l10n.vault_encrypt_upload_failed,
      run: (ctl) => provider.encryptUploadToRemoteCrypt(
        localPaths,
        context: context,
        onProgress: (_, p) => ctl.setOverall(p),
        onFileProgress: ctl.onFile,
      ),
    );
  }

  /// Remote **In-Place Encryption**: Encrypt the selected remote plaintext entry and write it back
  /// to the same remote directory.
  ///
  /// [paths] accepts both the `cryptremote://...` virtual path in the remote encryption tab and the
  /// real path of the backend in the ordinary remote directory (the provider internally parses the
  /// mount point according to the shape).
  ///
  /// The progress dialog is exactly the same as the local "encryption in place" (double-layered
  /// ring: the entire outer ring, the current file bytes in the inner ring). The historical
  /// implementation used a single-circle circular mask, which is inconsistent with the local look
  /// and feel (user feedback). Encryption is a "protection direction" operation and does not
  /// require safe session gates (clear text export is required).
  static Future<void> encryptRemoteInPlace(
    BuildContext context,
    FileManagerProvider provider,
    List<String> paths,
  ) async {
    final valid = paths.where((p) => p.isNotEmpty).toList();
    if (valid.isEmpty) return;
    if (!await ensureMasterPassword(context)) return;
    if (!context.mounted) return;
    final l10n = L10n.of(context);
    await _runRemoteCryptOp(
      context,
      message: l10n.vault_encrypting,
      doneMessage: l10n.vault_encrypt_done,
      failedLabel: l10n.vault_encrypt_upload_failed,
      run: (ctl) => provider.encryptRemoteInPlace(
        valid,
        onProgress: (_, p) => ctl.setOverall(p),
        onFileProgress: ctl.onFile,
      ),
    );
  }

  /// Remote **in-place decryption**: decrypt the remote ciphertext entry → leave a plaintext copy
  /// locally → write back the plaintext to replace the remote original ciphertext.
  ///
  /// [virtualPaths] is the `cryptremote://...` virtual path.
  static Future<void> decryptRemoteInPlace(
    BuildContext context,
    FileManagerProvider provider,
    List<String> virtualPaths,
  ) async {
    final valid = virtualPaths
        .where((v) => v.startsWith('cryptremote://'))
        .toList();
    if (valid.isEmpty) return;
    if (!await requireVaultSessionUnlock(context)) return;
    if (!await ensureMasterPassword(context)) return;
    if (!context.mounted) return;
    final l10n = L10n.of(context);
    await _runRemoteCryptOp(
      context,
      message: l10n.vault_decrypting,
      doneMessage: l10n.crypt_remote_download_done,
      failedLabel: l10n.crypt_remote_download_failed,
      run: (ctl) => provider.decryptRemoteInPlace(
        valid,
        onProgress: (_, p) => ctl.setOverall(p),
        onFileProgress: ctl.onFile,
      ),
    );
  }

  /// Unified shell for remote encryption and decryption operations: double-layered ring progress
  /// dialog (consistent with local encryption and decryption) + success/failure feedback.
  ///
  /// ⚠️ In the past, the remote link used [ProgressOverlay] (single circle + percentage), and the
  /// local link used [CryptProgressDialog] (double-layer ring). The two had a separate look and
  /// feel; here we adopt the latter.
  static Future<void> _runRemoteCryptOp(
    BuildContext context, {
    required String message,
    required String doneMessage,
    required String failedLabel,
    required Future<void> Function(CryptProgressController ctl) run,
  }) async {
    final ctl = CryptProgressController();
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => ValueListenableBuilder<CryptProgressData?>(
        valueListenable: ctl.notifier,
        builder: (_, v, __) => CryptProgressDialog(message: message, progress: v),
      ),
    );
    try {
      await run(ctl);
      if (context.mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(doneMessage), behavior: SnackBarBehavior.floating),
        );
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('$failedLabel: $e'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      ctl.dispose();
    }
  }
}
