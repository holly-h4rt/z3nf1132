import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../core/icon_fonts/broken_icons.dart';
import '../../core/utils.dart';
import '../../l10n/generated/app_localizations.dart';
import '../../providers/file_manager_provider.dart';

/// Clipboard panel (**the only implementation in the entire project**, shared by single window +
/// double window).
///
/// ## Multi-task clipboard (issue #36) Each copy/cut = one task ([ClipboardTask]), accumulated
/// storage (upper limit 20, the oldest will be automatically removed if exceeded). Panels are
/// displayed in groups according to tasks, and tasks are distinguished by **dividing lines**.
///
/// ## Each task operates independently (no shared set)
/// - Each task has its own **Clear** button (block header ✕) and its own **checkbox**
/// ("Keep after pasting"), do not affect each other.
/// - **Copy Task**: The checkbox is not checked by default ⇒ The task is **automatically cleared** after pasting;
/// If you check it and paste it, it will be retained (you can paste it to different locations multiple times).
/// - **Cut task**: **always automatically cleared** after pasting (the source file has been moved, leaving a dead path),
/// The prompt copy is displayed in the block without a check box.
/// - The "Clear" button at the bottom clears all tasks.
///
/// ## Display content The list items of each task are given icons and colors according to the
/// **real file type** (reuse [FileUtils.getIconForFile] / [FileUtils.getColorForFile], consistent
/// with the file list page; the directory uses the folder icon style in the user settings).
Future<void> showClipboardMenuSheet(
  BuildContext context, {
  required FileManagerProvider provider,
  required Future<void> Function(int taskIndex, {required bool clearAfterPaste}) onPaste,
}) {
  final l10n = L10n.of(context);
  final theme = Theme.of(context);
  // The checked state is directly hung on ClipboardTask.keepAfterPaste (retained with the task object,
  // The dialog is not lost when closed and reopened, and multi-tasking is independent), and the local map of the dialog is no longer used.
  // The maximum height of the panel list: adapts to the screen (large screens can display more tasks, and small screens ensure that the content can be scrolled),
  // Avoid hard-coding the height to squeeze subsequent tasks out of the visible area when "multi-tasking and multiple files".
  final maxPanelHeight =
      (MediaQuery.sizeOf(context).height * 0.7).clamp(240.0, 560.0).toDouble();

  return showDialog<void>(
    context: context,
    barrierColor: Colors.black26,
    builder: (_) => StatefulBuilder(
      builder: (sheetContext, setSheetState) {
        final tasks = provider.clipboardTasks;
        return Stack(
          children: [
            GestureDetector(
              onTap: () => Navigator.pop(sheetContext),
              child: Container(color: Colors.transparent),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: Container(
                margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  borderRadius: BorderRadius.circular(16),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.2),
                      blurRadius: 20,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Task list (multi-tasking: dividing line between tasks + independent pasting/checking/clearing of each task)
                    Flexible(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: maxPanelHeight),
                        child: ListView.builder(
                          shrinkWrap: true,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 4,
                          ),
                          itemCount: tasks.length,
                          itemBuilder: (_, i) {
                            final task = tasks[i];
                            return Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _ClipboardTaskBlock(
                                  task: task,
                                  folderIconOption:
                                      provider.folderIconOption,
                                  keepClipboard: task.keepAfterPaste,
                                  onToggleKeep: (v) {
                                    task.keepAfterPaste = v;
                                    setSheetState(() {});
                                  },
                                  onPasteTask: () async {
                                    Navigator.pop(sheetContext);
                                    await onPaste(
                                      i,
                                      clearAfterPaste: task.isCut
                                          ? true
                                          : !task.keepAfterPaste,
                                    );
                                  },
                                  onRemoveTask: () {
                                    provider.removeClipboardTask(i);
                                    setSheetState(() {});
                                  },
                                ),
                                // The dividing line between tasks (the last item is not shown)
                                if (i < tasks.length - 1)
                                  Divider(
                                    height: 12,
                                    thickness: 0.5,
                                    color: theme.colorScheme.outlineVariant
                                        .withValues(alpha: 0.5),
                                  ),
                              ],
                            );
                          },
                        ),
                      ),
                    ),
                    const SizedBox(height: 4),
                    // Bottom operation: Clear all (narrow) + Paste all (on the right, operate according to the checked status of each task)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                      child: Row(
                        children: [
                          // clear all(narrow)
                          Expanded(
                            flex: 1,
                            child: OutlinedButton(
                              onPressed: () {
                                Navigator.pop(sheetContext);
                                provider.clearClipboard();
                              },
                              style: OutlinedButton.styleFrom(
                                foregroundColor: theme.colorScheme.error,
                                side: BorderSide(
                                  color: theme.colorScheme.error.withValues(alpha: 
                                    0.25,
                                  ),
                                ),
                                padding: const EdgeInsets.symmetric(
                                  vertical: 8,
                                  horizontal: 4,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                              ),
                              child: _ButtonLabel(
                                text: l10n.ui_clear,
                                fontSize: 13,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          // Paste all: Paste all tasks in sequence; each task is based on its own check status
                          // (Checked = keep after pasting, unchecked = clear after pasting; cut tasks are always cleared)
                          Expanded(
                            flex: 3,
                            child: ElevatedButton.icon(
                              onPressed: () async {
                                Navigator.pop(sheetContext);
                                // Paste from back to front: the index remains valid when tasks are removed
                                for (int i = tasks.length - 1; i >= 0; i--) {
                                  final task = tasks[i];
                                  await onPaste(
                                    i,
                                    clearAfterPaste: task.isCut
                                        ? true
                                        : !task.keepAfterPaste,
                                  );
                                }
                              },
                              icon: const Icon(
                                Icons.content_paste,
                                size: 16,
                              ),
                              label: _ButtonLabel(
                                text: l10n.ui_paste,
                                fontSize: 14,
                                bold: true,
                              ),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: theme.colorScheme.primary,
                                foregroundColor: theme.colorScheme.onPrimary,
                                padding: const EdgeInsets.symmetric(
                                  vertical: 8,
                                  horizontal: 4,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    ),
  );
}

/// The maximum number of file entries displayed in a single task block: the excess is converged
/// with "+N" to avoid overly large selections and making a single task block too high (the entire
/// panel scales with the screen, this upper limit ensures smooth scrolling).
const int _kMaxVisibleTaskItems = 8;

/// A piece of content in the clipboard (only the fields required for display are taken).
class _ClipboardEntry {
  final String name;
  final bool isDirectory;

  const _ClipboardEntry({required this.name, required this.isDirectory});
}

/// Flatten a clipboard task into a display item.
///
/// Called before the popup panel (counted only once): It takes `stat` once to determine whether a
/// local entry is a directory. When placed in the build, synchronous IO will be triggered
/// repeatedly with reconstruction.
List<_ClipboardEntry> _collectTaskItems(ClipboardTask task) {
  if (task.isRemote) {
    return (task.remoteItems ?? const [])
        .map(
          (e) => _ClipboardEntry(name: e.name, isDirectory: e.isDirectory),
        )
        .toList();
  }
  return task.paths.map((path) {
    var isDir = false;
    try {
      isDir = FileSystemEntity.isDirectorySync(path);
    } catch (_) {
      // Restricted directory (Android/data, /data, etc.) metadata is displayed by the file icon when intercepted by FUSE.
      // Does not affect the paste itself.
    }
    return _ClipboardEntry(name: p.basename(path), isDirectory: isDir);
  }).toList();
}

/// A task block in the clipboard: header (icon + cut/copy N items + time + clear), file list,
/// bottom operation row (check box of the task + independent "Paste" button).
class _ClipboardTaskBlock extends StatelessWidget {
  final ClipboardTask task;
  final String folderIconOption;
  final bool keepClipboard;
  final ValueChanged<bool> onToggleKeep;
  final VoidCallback onPasteTask;
  final VoidCallback onRemoveTask;

  const _ClipboardTaskBlock({
    required this.task,
    required this.folderIconOption,
    required this.keepClipboard,
    required this.onToggleKeep,
    required this.onPasteTask,
    required this.onRemoveTask,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final items = _collectTaskItems(task);
    final prefix = task.isCut ? l10n.ui_cut : l10n.ui_copy;
    final t = task.createdAt;
    final time =
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Header: Icon + Cut/Copy N items + Time + Clear (this task)
        Row(
          children: [
            Icon(
              task.isCut ? Broken.scissor : Broken.clipboard,
              size: 16,
              color: task.isCut
                  ? Colors.orange
                  : theme.colorScheme.primary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                l10n.ui_cut_copy_items(prefix, items.length),
                style: theme.textTheme.labelSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: task.isCut
                      ? Colors.orange
                      : theme.colorScheme.primary,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Text(
              time,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
              ),
            ),
            const SizedBox(width: 2),
            IconButton(
              onPressed: onRemoveTask,
              icon: Icon(
                Broken.close_circle,
                size: 16,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
              ),
              visualDensity: VisualDensity.compact,
              tooltip: l10n.ui_clear,
            ),
          ],
        ),
        // File list: **Deliberately not using scrollable inner ListView** - vertical scrolling of the inner layer will conflict with the outer layer
        // The task list competes for vertical gestures, causing the outer layer to be unable to scroll and the "Paste" button of subsequent tasks to be scrolled forever.
        // No (when multi-tasking and multiple files, you can only use "Paste All" at the bottom). Change to a non-scrolling Column,
        // Let the entire content scroll together with the outer list; only the first N items are displayed for a single task, and the rest are converged with "+N".
        // It not only prevents the panel from being stretched or stuck due to oversized selections, but also ensures that the paste button for each task is accessible.
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final item in items.take(_kMaxVisibleTaskItems))
              _ClipboardItemRow(
                item: item,
                folderIconOption: folderIconOption,
              ),
            if (items.length > _kMaxVisibleTaskItems)
              _ClipboardMoreRow(
                count: items.length - _kMaxVisibleTaskItems,
              ),
          ],
        ),
        // Bottom operation row: check box (copy) or prompt (cut) for the task + independent paste button
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Row(
            children: [
              if (task.isCut)
                Expanded(
                  child: Text(
                    l10n.ui_cut_paste_hint,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                )
              else
                Expanded(
                  child: InkWell(
                    onTap: () => onToggleKeep(!keepClipboard),
                    borderRadius: BorderRadius.circular(8),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Checkbox(
                          value: keepClipboard,
                          onChanged: (v) =>
                              onToggleKeep(v ?? false),
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                        ),
                        const SizedBox(width: 2),
                        Flexible(
                          child: Text(
                            l10n.paste_keep_clipboard,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onSurface.withValues(alpha: 
                                0.8,
                              ),
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              const SizedBox(width: 8),
              // A separate paste button for this task
              ElevatedButton.icon(
                onPressed: onPasteTask,
                icon: const Icon(Icons.content_paste, size: 14),
                label: _ButtonLabel(
                  text: l10n.ui_paste,
                  fontSize: 13,
                  bold: true,
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: theme.colorScheme.primary,
                  foregroundColor: theme.colorScheme.onPrimary,
                  padding: const EdgeInsets.symmetric(
                    vertical: 6,
                    horizontal: 10,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// One line of the clipboard list: real file type icon + file name.
class _ClipboardItemRow extends StatelessWidget {
  final _ClipboardEntry item;
  final String folderIconOption;

  const _ClipboardItemRow({
    required this.item,
    required this.folderIconOption,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final icon = item.isDirectory
        ? FileUtils.getFolderIcon(folderIconOption)
        : FileUtils.getIconForFile(item.name);
    final color = item.isDirectory
        ? theme.colorScheme.primary
        : FileUtils.getColorForFile(item.name, context);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              item.name,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

/// "+N" convergence line when the file list in the task is truncated (the number of files outside
/// the upper limit is displayed).
class _ClipboardMoreRow extends StatelessWidget {
  final int count;

  const _ClipboardMoreRow({required this.count});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Icon(
            Icons.more_horiz,
            size: 16,
            color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
          ),
          const SizedBox(width: 8),
          Text(
            '+$count',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
            ),
          ),
        ],
      ),
    );
  }
}

/// Button copy: `FittedBox` Covers the horizontal overflow under "Non-Chinese language + system
/// large font size" (for example, German "Einfügen und löschen" is much longer than Chinese), and
/// shrinks it proportionally without truncation if necessary.
class _ButtonLabel extends StatelessWidget {
  final String text;
  final double fontSize;
  final bool bold;

  const _ButtonLabel({
    required this.text,
    required this.fontSize,
    this.bold = false,
  });

  @override
  Widget build(BuildContext context) {
    return FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(
        text,
        maxLines: 1,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: bold ? FontWeight.bold : FontWeight.w500,
        ),
      ),
    );
  }
}
