import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

import '../../core/utils.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/crypt/crypt.dart';

/// Sandbox encrypted directory browser (safe → click on the sandbox encrypted "folder")
///
/// The same set of interactions as `RemoteCryptExplorerScreen`, the difference is only in the data
/// source: here, [CryptDirectoryLister] of **local sandbox mount point** is used to directly
/// decrypt the column name on the disk and drill down to the subdirectory.
///
/// When you click on the file, hand it to [FileManagerProvider.openFile] (the unified opening link
/// of the crypt view): it will temporarily decrypt it into an entity file with the correct file
/// name, open it with the built-in viewer/player (apk uses the built-in installer), and
/// automatically clean up the temporary file after the operation is completed - do not rewrite this
/// logic on this page.
class SandboxCryptBrowserScreen extends StatefulWidget {
  /// Sandbox (`isSandboxMode`) mount point, the password must be completed with the master
  /// password.
  final CryptMountPoint mount;

  /// The **virtual (plain text) path** of the directory to be browsed, in the form
  /// `<sandboxRoot>/<plaintext directory name>`. Use virtual path instead of disk ciphertext path: The semantics of
  /// [CryptMountPoint.resolvePhysicalPath] is "plaintext virtual path → disk ciphertext path",
  /// which saves one directory scan.
  final String virtualPath;

  /// Display title (decrypted directory name)
  final String title;

  const SandboxCryptBrowserScreen({
    super.key,
    required this.mount,
    required this.virtualPath,
    this.title = '',
  });

  @override
  State<SandboxCryptBrowserScreen> createState() =>
      _SandboxCryptBrowserScreenState();
}

class _SandboxCryptBrowserScreenState extends State<SandboxCryptBrowserScreen> {
  bool _loading = true;
  String _error = '';
  List<CryptFileEntry> _entries = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    try {
      final entries = await CryptDirectoryLister(widget.mount)
          .listDirectory(widget.virtualPath);
      if (!mounted) return;
      setState(() {
        _entries = entries;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  Future<void> _open(CryptFileEntry entry) async {
    if (entry.isDirectory) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => SandboxCryptBrowserScreen(
            mount: widget.mount,
            virtualPath: entry.virtualPath,
            title: entry.name,
          ),
        ),
      );
      return;
    }
    // Open the link in a unified way: temporary decryption (use the decrypted real name for the extension) → built-in viewer/player/
    // Built-in installer → Automatically clean up temporary files after the operation.
    //
    // The picture additionally contains "Other pictures in the same directory": the encrypted entry is a ciphertext virtual path on the disk, and the viewer
    // Unable to render by yourself, you must switch to streaming decryption one by one URL ([collectCryptImageSiblings] has been processed)
    // ⇒ Otherwise, there will only be one picture after opening and cannot be slid left or right.
    //
    // ⚠️ The provider must be obtained before await **before using await: context may be unmounted before using await.
    final provider = context.read<FileManagerProvider>();
    final imageSiblings =
        await collectCryptImageSiblings(_entries, entry, mount: widget.mount);
    if (!mounted) return;
    provider.openFile(
      context,
      entry.virtualPath,
      siblingPaths: imageSiblings?.paths,
      siblingNames: imageSiblings?.names,
    );
  }

  String _formatSize(int size) {
    if (size <= 0) return '0 B';
    const suffixes = ['B', 'KB', 'MB', 'GB', 'TB'];
    var i = 0;
    var s = size.toDouble();
    while (s >= 1024 && i < suffixes.length - 1) {
      s /= 1024;
      i++;
    }
    return '${s.toStringAsFixed(1)} ${suffixes[i]}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title.isNotEmpty
            ? widget.title
            : l10n.vault_inplace_encrypt),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error.isNotEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.error_outline,
                            size: 48, color: theme.colorScheme.error),
                        const SizedBox(height: 12),
                        Text(
                          _error,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 13,
                            color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                          ),
                        ),
                        const SizedBox(height: 16),
                        TextButton(onPressed: _load, child: Text(l10n.ui_retry)),
                      ],
                    ),
                  ),
                )
              : _entries.isEmpty
                  ? Center(
                      child: Text(
                        l10n.vault_no_files,
                        style: TextStyle(
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                          fontSize: 13,
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      itemCount: _entries.length,
                      itemBuilder: (context, index) {
                        final e = _entries[index];
                        return _buildEntryTile(context, theme, l10n, isDark, e);
                      },
                    ),
    );
  }

  Widget _buildEntryTile(
    BuildContext context,
    ThemeData theme,
    L10n l10n,
    bool isDark,
    CryptFileEntry e,
  ) {
    final icon = e.isDirectory
        ? Icons.folder_rounded
        : FileUtils.getIconForFile(e.name);
    final color = e.isDirectory
        ? Colors.teal
        : FileUtils.getColorForFile(e.name, context);
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: isDark
            ? Colors.white.withValues(alpha: 0.03)
            : Colors.black.withValues(alpha: 0.02),
        borderRadius: BorderRadius.circular(14),
      ),
      child: ListTile(
        onTap: () => _open(e),
        leading: Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(icon, color: color, size: 24),
        ),
        title: Row(
          children: [
            Expanded(
              child: Text(
                e.name,
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (e.isEncrypted) ...[
              const SizedBox(width: 6),
              const Icon(Icons.lock, size: 13, color: Colors.teal),
            ],
          ],
        ),
        subtitle: Text(
          e.isDirectory ? l10n.vault_item_folder : _formatSize(e.size),
          style: TextStyle(
            fontSize: 11.5,
            color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
          ),
        ),
        trailing: e.isDirectory
            ? const Icon(Icons.chevron_right_rounded)
            : const Icon(Icons.play_circle_outline_rounded),
      ),
    );
  }
}
