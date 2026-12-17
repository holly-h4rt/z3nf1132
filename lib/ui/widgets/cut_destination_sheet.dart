import 'package:flutter/material.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../l10n/generated/app_localizations.dart';
import '../../providers/file_manager_provider.dart';

/// Destination selection for "Cut" in dual-window mode:
/// - Single window (or the other window cannot be located): perform the default cut (to clipboard); behavior unchanged;
/// - Dual window: show a bottom sheet with options — cut to clipboard / cut to the other window (immediately move to that window's current directory).
Future<void> handleCutWithDestination(
  BuildContext context,
  FileManagerProvider provider, {
  required List<String> paths,
  required Future<void> Function() defaultCut,
}) async {
  if (paths.isEmpty) return;

  // Single window or other window not found: keep the original behavior
  if (!provider.enableSplitScreen || provider.tabs.length < 2) {
    await defaultCut();
    return;
  }
  final targetTab = provider.otherPaneTabIndexForPath(paths.first);
  if (targetTab < 0) {
    await defaultCut();
    return;
  }

  final l10n = L10n.of(context);
  final choice = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: Icon(
              Broken.clipboard,
              color: Theme.of(ctx).colorScheme.primary,
            ),
            title: Text(l10n.cut_to_clipboard),
            onTap: () => Navigator.pop(ctx, 'clipboard'),
          ),
          ListTile(
            leading: Icon(
              Icons.drive_file_move_rounded,
              color: Theme.of(ctx).colorScheme.primary,
            ),
            title: Text(l10n.cut_to_other_window),
            onTap: () => Navigator.pop(ctx, 'other_window'),
          ),
        ],
      ),
    ),
  );
  if (choice == null || !context.mounted) return;

  // Run the existing cut first (local/remote clipboard is handled uniformly by cutFile/cutSelected)
  await defaultCut();
  // Option two: immediately paste (move) into the other window's current directory
  if (choice == 'other_window') {
    if (!context.mounted) return;
    await provider.pasteFileToTab(context, targetTab, clearAfterPaste: true);
  }
}
