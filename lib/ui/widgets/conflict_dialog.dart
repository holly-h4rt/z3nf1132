import 'dart:io';
import 'package:flutter/material.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../core/utils.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

enum ConflictResult {
  overwrite,
  keepBoth,
  skip,
  rename,
  cancel,
}

class ConflictDialogResponse {
  final ConflictResult result;
  final bool applyToAll;
  final String? customName;

  ConflictDialogResponse({
    required this.result,
    required this.applyToAll,
    this.customName,
  });
}

/// The source of "size/modification time" in the conflict dialog.
///
/// These two items of local files are obtained by the dialog itself `stat()`; **remote files do not
/// have a local path** and can only be brought in by the caller from the remote directory list
/// entry. If omitted (e.g. still passing `File('')`), Dart's `File('').stat()` will not throw an
/// exception, but return `size: -1 / 1970-01-01`; after `formatBytes`, the size becomes "0 B", the
/// time becomes "1970-01-01", and the dialog displays these two placeholder values as real
/// information (historical behavior when pasting duplicate names remotely).
///
/// If the field is null, it means "unknown", and the dialog displays `—`.
class ConflictFileInfo {
  final int? size;
  final DateTime? modified;
  const ConflictFileInfo({this.size, this.modified});
}

/// Parse the "size/modification time" on one side of the conflict dialog.
///
/// - [given] non-empty (remote entry/known to the caller) → adopted directly, **does not call local stat**;
/// - Otherwise do `stat()` for local [file]: `notFound` (with **empty path** - Dart for
/// `File('').stat()` does not throw an exception, but returns `size: -1 / 1970-01-01`) along with any exceptions
/// They are all classified as **Unknown** and displayed as `—` in the dialog. Placeholder values will never be displayed as real information.
///
/// Extract the top-level function for unit testing (FakeAsync does not drive `dart:io` in the
/// widget test and cannot cover the real stat branch).
Future<ConflictFileInfo> resolveConflictFileInfo(
  File file,
  ConflictFileInfo? given,
) async {
  if (given != null) return given;
  try {
    final stat = await file.stat();
    if (stat.type == FileSystemEntityType.notFound) {
      return const ConflictFileInfo();
    }
    return ConflictFileInfo(
      size: stat.size >= 0 ? stat.size : null,
      modified: stat.modified.millisecondsSinceEpoch > 0 ? stat.modified : null,
    );
  } catch (_) {
    return const ConflictFileInfo();
  }
}

class ConflictDialog extends StatefulWidget {
  final String fileName;
  final File sourceFile;
  final File destFile;

  /// Information about remote files (or targets that have not yet been written to disk): If
  /// provided, local `stat()` will no longer be performed on this side.
  final ConflictFileInfo? sourceInfo;
  final ConflictFileInfo? destInfo;

  const ConflictDialog({
    super.key,
    required this.fileName,
    required this.sourceFile,
    required this.destFile,
    this.sourceInfo,
    this.destInfo,
  });

  static Future<ConflictDialogResponse?> show(
    BuildContext context, {
    required String fileName,
    required File sourceFile,
    required File destFile,
    ConflictFileInfo? sourceInfo,
    ConflictFileInfo? destInfo,
  }) {
    return showDialog<ConflictDialogResponse>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ConflictDialog(
        fileName: fileName,
        sourceFile: sourceFile,
        destFile: destFile,
        sourceInfo: sourceInfo,
        destInfo: destInfo,
      ),
    );
  }

  @override
  State<ConflictDialog> createState() => _ConflictDialogState();
}

class _ConflictDialogState extends State<ConflictDialog> {
  bool _applyToAll = false;
  ConflictFileInfo _sourceInfo = const ConflictFileInfo();
  ConflictFileInfo _destInfo = const ConflictFileInfo();
  bool _infosLoaded = false;

  @override
  void initState() {
    super.initState();
    _loadStats();
  }

  /// Parse the "size/modification time" on both sides (see the top-level [resolveConflictFileInfo]
  /// for implementation).
  ///
  /// Regardless of success or failure, `_infosLoaded` will be set to true - the dialog will never
  /// get stuck on the spinner (in historical implementation, if stat throws an exception, it will
  /// spin forever, and during a remote conflict, the user will only sees an infinite loading
  /// spinner).
  Future<void> _loadStats() async {
    final src = await resolveConflictFileInfo(widget.sourceFile, widget.sourceInfo);
    final dst = await resolveConflictFileInfo(widget.destFile, widget.destInfo);
    if (!mounted) return;
    setState(() {
      _sourceInfo = src;
      _destInfo = dst;
      _infosLoaded = true;
    });
  }

  /// Whether the source file is newer than the target.
  ///
  /// If the modification time of either side is unknown, null is returned → no decision is made,
  /// and the "newer" indicator is not displayed on both sides (it is common for remote directory
  /// listings to fail to obtain mtime, so comparisons with unknown values cannot be relied on).
  bool? get _srcNewer {
    final src = _sourceInfo.modified;
    final dst = _destInfo.modified;
    if (src == null || dst == null || src == dst) return null;
    return src.isAfter(dst);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return AlertDialog(
      title: Row(
        children: [
          Icon(Broken.warning_2, color: Colors.orange, size: 28),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              L10n.of(context).msg_file_exists,
              style: TextStyle(fontWeight: FontWeight.bold),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      content: SizedBox(
        width: MediaQuery.of(context).size.width * 0.9,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              L10n.of(context).msg_file_exists_desc(widget.fileName),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
              ),
            ),
            const SizedBox(height: 20),
            
            // Side-by-side or stacked file details comparison
            // Only when the time on both sides is known is it determined to be "newer", otherwise it will not be highlighted (to avoid comparing unknown values).
            if (_infosLoaded)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Existing File Card
                  Expanded(
                    child: _buildFileComparisonCard(
                      theme: theme,
                      title: L10n.of(context).msg_existing_file,
                      size: _destInfo.size,
                      modified: _destInfo.modified,
                      isNewer: _srcNewer == false,
                    ),
                  ),
                  const SizedBox(width: 12),
                  // New File Card
                  Expanded(
                    child: _buildFileComparisonCard(
                      theme: theme,
                      title: L10n.of(context).msge48a7157,
                      size: _sourceInfo.size,
                      modified: _sourceInfo.modified,
                      isNewer: _srcNewer == true,
                    ),
                  ),
                ],
              )
            else
              const Center(
                child: Padding(
                  padding: EdgeInsets.all(16.0),
                  child: CircularProgressIndicator(),
                ),
              ),
            const SizedBox(height: 20),

            // Checkbox for Apply to All
            InkWell(
              onTap: () => setState(() => _applyToAll = !_applyToAll),
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8.0, horizontal: 4.0),
                child: Row(
                  children: [
                    SizedBox(
                      width: 24,
                      height: 24,
                      child: Checkbox(
                        value: _applyToAll,
                        onChanged: (val) => setState(() => _applyToAll = val ?? false),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        L10n.of(context).msge59e35b5,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 20),

            // Action Buttons Layout
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Row 1: Skip + Overwrite
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => Navigator.pop(
                          context,
                          ConflictDialogResponse(result: ConflictResult.skip, applyToAll: _applyToAll),
                        ),
                        style: OutlinedButton.styleFrom(
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                        child: Text(L10n.of(context).msg_skip_file),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => Navigator.pop(
                          context,
                          ConflictDialogResponse(result: ConflictResult.overwrite, applyToAll: _applyToAll),
                        ),
                        style: OutlinedButton.styleFrom(
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                        child: Text(L10n.of(context).msg_overwrite_file),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                // Row 2: Keep Both + Rename
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => Navigator.pop(
                          context,
                          ConflictDialogResponse(result: ConflictResult.keepBoth, applyToAll: _applyToAll),
                        ),
                        style: OutlinedButton.styleFrom(
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                        child: Text(L10n.of(context).msg27dfaae5),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () async {
                          final newName = await _showRenameDialog(context, widget.fileName);
                          if (newName != null && newName.isNotEmpty && context.mounted) {
                            Navigator.pop(
                              context,
                              ConflictDialogResponse(
                                result: ConflictResult.rename,
                                applyToAll: _applyToAll,
                                customName: newName,
                              ),
                            );
                          }
                        },
                        style: OutlinedButton.styleFrom(
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                        child: Text(L10n.of(context).msgc8ce4b36),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                // Row 3: Cancel (left aligned)
                Row(
                  children: [
                    TextButton(
                      onPressed: () => Navigator.pop(
                        context,
                        ConflictDialogResponse(result: ConflictResult.cancel, applyToAll: false),
                      ),
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.redAccent,
                      ),
                      child: Text(L10n.of(context).msg_cancel_paste, style: TextStyle(fontWeight: FontWeight.bold)),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFileComparisonCard({
    required ThemeData theme,
    required String title,
    required int? size,
    required DateTime? modified,
    required bool isNewer,
  }) {
    // Remote entries often don't get size/time (the listing API doesn't return them) → show "-" instead of 0 / 1970.
    final sizeText = (size != null && size >= 0)
        ? FileUtils.formatBytes(size, 2)
        : '—';
    final dateText = modified != null ? FileUtils.formatDate(modified) : '—';
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceVariant.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isNewer ? theme.colorScheme.primary.withValues(alpha: 0.4) : theme.dividerColor.withValues(alpha: 0.1),
          width: isNewer ? 1.8 : 1.0,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 13,
                  color: isNewer ? theme.colorScheme.primary : theme.colorScheme.onSurface,
                ),
              ),
              // (The original "newer" text badge has been removed: only newer cards have logos, resulting in two cards on the left and right
              // The height is inconsistent; which card is updated is expressed by the primary color border + the primary color highlight of the title, and the height is constant.)
            ],
          ),
          const SizedBox(height: 8),
          Text(
            sizeText,
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
          ),
          const SizedBox(height: 4),
          Text(
            dateText,
            style: TextStyle(
              fontSize: 11,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ],
      ),
    );
  }

  Future<String?> _showRenameDialog(BuildContext context, String currentName) {
    final controller = TextEditingController(text: currentName);
    // Select the base file name (excluding the extension), and place the cursor before the extension to avoid accidentally changing the suffix.
    final dot = currentName.lastIndexOf('.');
    final cutoff = dot > 0 ? dot : currentName.length;
    controller.selection = TextSelection(baseOffset: 0, extentOffset: cutoff);
    return showDialog<String>(
      context: context,
      builder: (ctx) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          controller.selection = TextSelection(baseOffset: 0, extentOffset: cutoff);
        });
        return AlertDialog(
          title: Text(L10n.of(context).msg6cfbf05d),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: InputDecoration(
              labelText: L10n.of(context).msg_new_file_name,
              border: OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(L10n.of(context).ui_cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, controller.text.trim()),
              child: Text(L10n.of(context).msgc8ce4b36),
            ),
          ],
        );
      },
    );
  }
}
