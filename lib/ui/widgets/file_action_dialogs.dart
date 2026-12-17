import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../core/file_name_validation.dart';
import '../../core/utils.dart';
import '../../services/apk_installer_service.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../../providers/file_manager_provider.dart';
import '../../services/preferences_service.dart';
import '../../services/recycle_bin_service.dart';
import 'package:path/path.dart' as p;

/// Delete a single item to be deleted (file icon + file name) displayed in the confirmation dialog.
class DeleteConfirmItem {
  const DeleteConfirmItem({required this.name, this.isDirectory = false});

  /// Display name (without path).
  final String name;

  /// Directory or not: Determine whether the icon uses a folder or a file icon determined by
  /// extension.
  final bool isDirectory;
}

/// Collection of items to be deleted: comes with "preview upper limit + hidden count".
///
/// When the user selects thousands of files at a time, the dialog only lists the first
/// [FileActionDialogs.maxPreviewItems] items, and the remaining ones are merged into one line
/// "There are N items left" - which not only retains the preview meaning of "see clearly what is
/// deleted", but also prevents the first frame of the dialog from building thousands of lines.
class DeleteConfirmItems {
  /// Constructed from the full list of entries (internally truncated to the preview cap).
  ///
  /// [recycleBinSupported]: When the path source does not contain path information (such as album
  /// entries), it is determined by the caller and passed in; when a mixed local + remote selection
  /// is made, false is passed as long as the remote entry is included.
  factory DeleteConfirmItems.from(
    Iterable<DeleteConfirmItem> all, {
    bool recycleBinSupported = true,
  }) {
    final preview = all
        .take(FileActionDialogs.maxPreviewItems)
        .toList(growable: false);
    return DeleteConfirmItems._(
      preview,
      all.length,
      recycleBinSupported: recycleBinSupported,
    );
  }

  const DeleteConfirmItems._(
    this.items,
    this.totalCount, {
    this.recycleBinSupported = true,
  });

  /// Entries actually participating in the preview (truncated).
  final List<DeleteConfirmItem> items;

  /// The actual total number of items to be deleted.
  final int totalCount;

  /// Whether all items to be deleted support "Move to Recycle Bin". Remote (remote:// /
  /// cryptremote://), zip:// entries in the compressed package will not go through the recycle bin
  /// when deleted. When false, the "Move to recycle bin" checkbox in the confirmation dialog will
  /// be gray and disabled (unchecked), faithfully reflecting the deletion behavior.
  final bool recycleBinSupported;

  /// The number of items that are not displayed one by one because they exceed the upper limit.
  int get hiddenCount => totalCount - items.length;

  bool get isNotEmpty => totalCount > 0;
}

class FileActionDialogs {
  static Future<String?> showTextInputDialog(
    BuildContext context, {
    required String title,
    required String hint,
    String initialValue = '',
    required String actionText,

    /// When true, the main body of the file name (excluding the extension) is automatically
    /// selected, and the cursor is placed before the extension, making it easy to rename and making
    /// it difficult to change the suffix by mistake. Generally only used to rename scenes.
    bool selectNameWithoutExtension = false,
  }) async {
    final controller = TextEditingController(text: initialValue);
    // Calculate the initial selection range: if there is an extension, select the main body (without the dot), otherwise select the entire name.
    TextSelection? initialSelection;
    if (selectNameWithoutExtension) {
      final dot = initialValue.lastIndexOf('.');
      final cutoff = dot > 0 ? dot : initialValue.length;
      initialSelection = TextSelection(baseOffset: 0, extentOffset: cutoff);
      controller.selection = initialSelection;
    }

    return showDialog<String>(
      context: context,
      builder: (context) {
        // Autofocus may move the cursor to the end of the text, and then force the "selected subject" range to be applied after the first frame.
        if (initialSelection != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            controller.selection = initialSelection!;
          });
        }
        return AlertDialog(
          title: Text(title),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          content: TextField(
            controller: controller,
            decoration: InputDecoration(
              hintText: hint,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(
                  color: Theme.of(context).colorScheme.primary,
                  width: 2,
                ),
              ),
            ),
            autofocus: true,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(L10n.of(context).ui_cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, controller.text),
              style: FilledButton.styleFrom(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              child: Text(actionText),
            ),
          ],
        );
      },
    );
  }

  /// Unified entry for deletion confirmation: When the "Delete file confirmation" switch in the
  /// settings is turned off, it directly returns (true, null) (the dialog is skipped, and the
  /// recycle bin is left to the caller according to the existing default behavior set by the
  /// recycle bin); when it is turned on, a confirmation dialog box with a "Move to the recycle bin"
  /// check box and a "Don't prompt again" button pops up ("Don't prompt again" is located to the
  /// left of "Cancel", click it to be reminded twice of the recovery path).
  ///
  /// When [items] is not empty, the dialog will be accompanied by a "preview of items to be
  /// deleted" (icon + file name), and the height will adapt to the number of items, allowing users
  /// to see exactly what has been deleted before clicking to delete.
  ///
  /// Return `(confirmed, moveToTrash)`:
  /// - confirmed: whether the user confirms the deletion;
  /// - moveToTrash: Whether this deletion will be moved to the recycle bin. Only when "a dialog pops up and the user confirms"
  /// Non-empty (check box state); null when the dialog is skipped or canceled by the user, the caller should fall back to
  /// The default behavior of the recycle bin settings.
  static Future<(bool, bool?)> showDeleteConfirmDialog(
    BuildContext context, {
    required String content,
    DeleteConfirmItems? items,
    bool? recycleBinSupported,
  }) async {
    // Switch off → delete directly without dialog
    if (!PreferencesService.getDeleteConfirmEnabled()) return (true, null);
    return showConfirmDialog(
      context,
      content: content,
      showSkipCheckbox: true,
      showRecycleBinCheckbox: true,
      items: items,
      // Priority is given when explicitly passed in (for example, the pure server path in the remote tab page does not have the remote:// prefix,
      // The path cannot be determined automatically and is passed in by the caller according to the browsing context).
      recycleBinSupported:
          recycleBinSupported ?? items?.recycleBinSupported ?? true,
    );
  }

  /// The maximum number of items listed in the preview area (excess items are combined into "N more
  /// items").
  static const int maxPreviewItems = 50;

  /// The maximum number of rows visible in the preview area at the same time (the excess rows are
  /// scrolled inside the preview area).
  static const int maxVisibleRows = 5;

  /// The height of a single line (including white space) is used to calculate the height of the
  /// preview area based on the number of lines.
  static const double previewRowExtent = 52.0;

  /// Determine whether the path to be deleted supports "move to the recycle bin": if any entry is
  /// remote (remote:// / cryptremote://) or zip:// in the compressed package, it is not supported
  /// (deletion of these branches does not go through the recycle bin, see
  /// FileManagerProvider.deleteFile).
  static bool pathsSupportRecycleBin(Iterable<String> paths) {
    for (final path in paths) {
      if (path.startsWith('remote://') ||
          path.startsWith('cryptremote://') ||
          path.startsWith('zip://')) {
        return false;
      }
    }
    return true;
  }

  /// Constructed from a path list [DeleteConfirmItems]: Each deletion entry shares the same set of
  /// naming/directory determination logic to avoid writing a copy of `p.basename` + `existsSync`
  /// for each call point.
  ///
  /// - Name goes [FileUtils.zipEntryDisplayName]: directory entry of zip:// with trailing slash,
  /// `p.basename` will get the empty string;
  /// - Whether directory: zip entries look for trailing slash, local entries `Directory.existsSync()`,
  /// The remote entry (`remote://`) cannot be determined and is processed as a file (only the icon is affected);
  /// - Do pure O(n) counting on `toList()` first, then synchronize stat after **truncation** - will not
  /// Each of the thousands of selected items will be played once.
  static DeleteConfirmItems itemsFromPaths(Iterable<String> paths) {
    final all = paths.toList(growable: false);
    final preview = all
        .take(maxPreviewItems)
        .map(
          (path) => DeleteConfirmItem(
            name: _displayNameForPath(path),
            isDirectory: _isDirectoryPathSync(path),
          ),
        )
        .toList(growable: false);
    return DeleteConfirmItems._(
      preview,
      all.length,
      recycleBinSupported: pathsSupportRecycleBin(all),
    );
  }

  static String _displayNameForPath(String path) {
    final name = FileUtils.zipEntryDisplayName(path) ?? p.posix.basename(path);
    return name.isEmpty ? path : name;
  }

  static bool _isDirectoryPathSync(String path) {
    if (path.endsWith('/')) return true; // zip:// directory entry
    if (path.startsWith('remote://') || path.startsWith('zip://')) return false;
    try {
      return Directory(path).existsSync();
    } catch (_) {
      return false;
    }
  }

  /// Universal confirmation dialog (delete confirmation body).
  ///
  /// Returns `(confirmed, moveToTrash)`, see [showDeleteConfirmDialog] for semantics:
  /// - When [showRecycleBinCheckbox] is true, the "Move to Recycle Bin" check box is displayed. After confirmation
  /// The second element is in the checked state; when it is false, it is always null.
  /// - [items] carries [DeleteConfirmItems.recycleBinSupported] as false
  /// (entry in remote/zip), the check box is gray disabled and unchecked, and moveToTrash is always
  /// false - These deletions do not go through the Recycle Bin.
  /// - When [showRecycleBinCheckbox] is true and the user checks it but the recycle bin function is not turned on,
  /// Confirming the deletion will **automatically open the recycle bin** (write prefs); uncheck not to write back any settings.
  /// - When [showSkipCheckbox] is true, provide a "Don't prompt again" button to the left of "Cancel";
  /// After clicking, a second reminder will appear to inform you of the recovery path. After the user confirms, the deletion confirmation will be closed and the deletion will be executed.
  static Future<(bool, bool?)> showConfirmDialog(
    BuildContext context, {
    required String content,
    bool showSkipCheckbox = false,
    bool showRecycleBinCheckbox = false,
    DeleteConfirmItems? items,
    bool? recycleBinSupported,
  }) async {
    // The context in the dialog is hung on the Overlay, and the Provider at the top of the page cannot be obtained;
    // After persisting "no more prompts", the memory state must be synchronized with the page context passed in by the caller.
    final pageContext = context;
    // Entries in remote/zip are deleted without going through the recycle bin: the check box is gray, disabled and unchecked.
    // Truthfully reflect the actual behavior of "direct deletion". Explicit parameters take precedence over items built-in evaluation.
    final binSupported =
        recycleBinSupported ?? items?.recycleBinSupported ?? true;
    // The initial state of the check box follows the recycle bin settings: it is checked by default when it is turned on, and it is not checked by default when it is not turned on.
    final recycleBinWasEnabled = RecycleBinService.isEnabled() && binSupported;
    var moveToTrash = recycleBinWasEnabled;
    final result = await showDialog<(bool, bool)>(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setState) {
            return AlertDialog(
              // The default maximum width of AlertDialog is only 320dp, and there are three buttons in German and German languages.
              // (No more prompts/cancel/delete) The total length of text will burst the dialog and the delete button will overflow the screen.
              // Relax to a maximum of 440dp without exceeding the screen width minus margins.
              constraints: BoxConstraints(
                minWidth: 280,
                maxWidth: (MediaQuery.sizeOf(context).width - 40).clamp(
                  280.0,
                  440.0,
                ),
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(content),
                  if (items != null && items.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    _DeleteItemsPreview(items: items),
                  ],
                  // "Move to Recycle Bin" is an immediate choice for this action and remains in the content area;
                  // "Don't Prompt Again" is a persistent preference that has been moved to the left of "Cancel" in the row of buttons.
                  if (showRecycleBinCheckbox) ...[
                    const SizedBox(height: 8),
                    CheckboxListTile(
                      value: moveToTrash,
                      // Deleted entries in remote/zip will not be entered into the recycle bin: disable the check box (gray),
                      // Users cannot check it to avoid the misunderstanding of "thinking it will go into the recycle bin".
                      onChanged: binSupported
                          ? (v) => setState(() => moveToTrash = v ?? false)
                          : null,
                      controlAffinity: ListTileControlAffinity.leading,
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        L10n.of(context).ui_move_to_recycle_bin,
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ],
                  // "Don't prompt again" has been moved to the left of "Cancel" in the actions below.
                ],
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              // If you put three buttons directly into actions (OverflowBar) under low dpi/narrow screen,
              // They will be squeezed into vertical rows and all will be on the right. Change it here to a Row: the three buttons are always in the same row.
              // "Don't prompt again" and "Cancel" are wrapped with Flexible(loose), and the text in the button is in long language.
              // Wrap the line instead of pushing "delete" to the next line; "delete" has a fixed width to keep it eye-catching.
              actions: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    // "Don't prompt again" no longer uses a check box, but an independent button is placed to the left of "Cancel":
                    // After clicking, the recovery path will be reminded twice, and then the deletion confirmation will be closed and the deletion will be executed.
                    if (showSkipCheckbox)
                      Flexible(
                        fit: FlexFit.loose,
                        child: TextButton(
                          onPressed: () async {
                            final l10n = L10n.of(context);
                            final accepted = await showDialog<bool>(
                              context: context,
                              builder: (ctx) => AlertDialog(
                                title: Text(l10n.ui_delete_confirm_dont_ask_title),
                                content: Text(l10n.ui_delete_confirm_dont_ask_hint),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(20),
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx, false),
                                    child: Text(l10n.ui_cancel),
                                  ),
                                  FilledButton(
                                    onPressed: () => Navigator.pop(ctx, true),
                                    style: FilledButton.styleFrom(
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                    ),
                                    child: Text(l10n.ui_confirm),
                                  ),
                                ],
                              ),
                            );
                            if (accepted != true) return;
                            await PreferencesService
                                .saveDeleteConfirmEnabled(false);
                            if (!pageContext.mounted) return;
                            try {
                              pageContext
                                  .read<FileManagerProvider>()
                                  .setDeleteConfirmEnabled(false);
                            } catch (_) {}
                            if (context.mounted) {
                              Navigator.pop(context, (true, moveToTrash));
                            }
                          },
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: Text(
                            L10n.of(context).ui_delete_confirm_dont_ask,
                            style: const TextStyle(fontSize: 13),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ),
                    if (showSkipCheckbox) const SizedBox(width: 4),
                    Flexible(
                      fit: FlexFit.loose,
                      child: TextButton(
                        onPressed: () => Navigator.pop(context, (false, false)),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Text(
                          L10n.of(context).ui_cancel,
                          style: const TextStyle(fontSize: 13),
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    FilledButton(
                      onPressed: () =>
                          Navigator.pop(context, (true, moveToTrash)),
                      style: FilledButton.styleFrom(
                        backgroundColor: Colors.red,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        minimumSize: const Size(64, 36),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(
                        L10n.of(context).ui_delete,
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ],
                ),
              ],
            );
          },
        );
      },
    );
    final confirmed = result?.$1 ?? false;
    // The persistence of "Don't prompt again" has been completed in the secondary reminder of the button, and the settings will not be repeated here.
    // "Move to recycle bin" is checked but the recycle bin function is not turned on → it will be turned on automatically when deletion is confirmed
    // (Write to prefs, and the next dialog will be checked by default; uncheck it and never close the recycle bin setting).
    if (confirmed && showRecycleBinCheckbox && moveToTrash && !recycleBinWasEnabled) {
      try {
        await RecycleBinService.setEnabled(true);
      } catch (_) {}
    }
    return (
      confirmed,
      confirmed && showRecycleBinCheckbox ? moveToTrash : null,
    );
  }

  /// Displays a rename input dialog box and prompts the user for confirmation when a file extension
  /// change is detected. Returns the final confirmed new name; returns null if the user cancels.
  static Future<String?> showRenameDialog(
    BuildContext context, {
    required String currentName,
    required String title,
    required String hint,
    required String actionText,
  }) async {
    final newName = await showTextInputDialog(
      context,
      title: title,
      hint: hint,
      initialValue: currentName,
      actionText: actionText,
      selectNameWithoutExtension: true,
    );
    if (newName == null || newName.isEmpty || newName == currentName) {
      return newName;
    }
    // Name validity verification: reject illegal names containing path separators, etc. Historically renamed to users
    // Entering zero parity, names with '/' spell out nested paths (a.jpg → a.jpg/a.jpg),
    // rename() The fallback logic after failure will actually create the folder with the same name - shown as
    // "Automatically create a folder with the same name, and the files are placed in the folder."
    final problem = validateFileName(newName);
    if (problem != null) {
      await showWarningDialog(
        context,
        title: L10n.of(context).msg_name_invalid_title,
        content: fileNameProblemText(L10n.of(context), problem),
      );
      return null;
    }
    // Detect whether the suffix name has changed (for files, not directories)
    final oldExt = _extractExtension(currentName);
    final newExt = _extractExtension(newName);
    // Directories usually have no suffix or the suffix is meaningless; it is only prompted when the original file name has a suffix and is changed.
    if (oldExt.isNotEmpty && oldExt.toLowerCase() != newExt.toLowerCase()) {
      final l10n = L10n.of(context);
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          return AlertDialog(
            title: Text(l10n.msg_rename_extension_warning_title),
            content: Text(l10n.msg_rename_extension_warning_content),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(l10n.ui_cancel),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                style: FilledButton.styleFrom(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: Text(l10n.msg_rename_extension_confirm),
              ),
            ],
          );
        },
      );
      if (confirmed != true) {
        return null;
      }
    }
    return newName;
  }

  /// Extract file name suffix (without dot), return empty string without suffix
  static String _extractExtension(String name) {
    final lastDot = name.lastIndexOf('.');
    // File names starting with a dot (such as.gitignore) are considered to have no suffix
    if (lastDot <= 0) return '';
    return name.substring(lastDot + 1);
  }

  static Future<void> showWarningDialog(
    BuildContext context, {
    required String title,
    required String content,
  }) async {
    await showDialog<void>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: Text(title),
          content: Text(content),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(context),
              style: FilledButton.styleFrom(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              child: Text(L10n.of(context).ui_confirm),
            ),
          ],
        );
      },
    );
  }

  /// Choose a group when collecting. Returning null indicates user cancellation; returning ''
  /// indicates default grouping; returning a non-empty string indicates group name.
  static Future<String?> showFavoriteGroupPicker(
    BuildContext context, {
    required List<String> existingGroups,
    String? currentGroup,
  }) async {
    final l10n = L10n.of(context);
    final newGroupController = TextEditingController(text: currentGroup);
    const newGroupValue = '__new__';
    final isExisting =
        currentGroup != null &&
        currentGroup.isNotEmpty &&
        existingGroups.contains(currentGroup);
    String? selectedGroup = isExisting
        ? currentGroup
        : (currentGroup != null && currentGroup.isNotEmpty
              ? newGroupValue
              : null);

    return showDialog<String?>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSt) => AlertDialog(
          title: Text(l10n.ui_select_group),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                InputDecorator(
                  decoration: InputDecoration(labelText: l10n.ui_group),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String?>(
                      value: selectedGroup,
                      isDense: true,
                      isExpanded: true,
                      items: [
                        DropdownMenuItem(
                          value: null,
                          child: Text(l10n.ui_default_group),
                        ),
                        ...existingGroups.map(
                          (g) => DropdownMenuItem(value: g, child: Text(g)),
                        ),
                        DropdownMenuItem(
                          value: newGroupValue,
                          child: Text(l10n.ui_new_group),
                        ),
                      ],
                      onChanged: (v) => setSt(() => selectedGroup = v),
                    ),
                  ),
                ),
                if (selectedGroup == newGroupValue) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: newGroupController,
                    decoration: InputDecoration(labelText: l10n.ui_group_name),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(l10n.ui_cancel),
            ),
            FilledButton(
              onPressed: () {
                String? group;
                if (selectedGroup == newGroupValue) {
                  group = newGroupController.text.trim();
                  if (group.isEmpty) {
                    ScaffoldMessenger.of(ctx).showSnackBar(
                      SnackBar(content: Text(l10n.msg_please_enter_group_name)),
                    );
                    return;
                  }
                } else {
                  group = selectedGroup;
                }
                Navigator.pop(ctx, group ?? '');
              },
              style: FilledButton.styleFrom(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              child: Text(l10n.ui_save),
            ),
          ],
        ),
      ),
    );
  }

  /// Edit existing collection (name/path/group). Prefill the initial* value; confirm and return
  /// [FavoriteEditResult], cancel and return null.
  static Future<FavoriteEditResult?> showFavoriteEditor(
    BuildContext context, {
    required List<String> existingGroups,
    required String initialPath,
    required String initialName,
    String? initialGroup,
  }) async {
    final l10n = L10n.of(context);
    final pathController = TextEditingController(text: initialPath);
    final nameController = TextEditingController(text: initialName);
    final newGroupController = TextEditingController(text: initialGroup);
    const newGroupValue = '__new__';
    final isExisting =
        initialGroup != null &&
        initialGroup.isNotEmpty &&
        existingGroups.contains(initialGroup);
    String? selectedGroup = isExisting
        ? initialGroup
        : (initialGroup != null && initialGroup.isNotEmpty
              ? newGroupValue
              : null);

    return showDialog<FavoriteEditResult>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSt) => AlertDialog(
          title: Text(l10n.ui_edit_favorite),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: pathController,
                  decoration: InputDecoration(labelText: l10n.ui_path),
                  keyboardType: TextInputType.text,
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: nameController,
                  decoration: InputDecoration(labelText: l10n.ui_name),
                  keyboardType: TextInputType.text,
                ),
                const SizedBox(height: 12),
                InputDecorator(
                  decoration: InputDecoration(labelText: l10n.ui_group),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String?>(
                      value: selectedGroup,
                      isDense: true,
                      isExpanded: true,
                      items: [
                        DropdownMenuItem(
                          value: null,
                          child: Text(l10n.ui_default_group),
                        ),
                        ...existingGroups.map(
                          (g) => DropdownMenuItem(value: g, child: Text(g)),
                        ),
                        DropdownMenuItem(
                          value: newGroupValue,
                          child: Text(l10n.ui_new_group),
                        ),
                      ],
                      onChanged: (v) => setSt(() => selectedGroup = v),
                    ),
                  ),
                ),
                if (selectedGroup == newGroupValue) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: newGroupController,
                    decoration: InputDecoration(labelText: l10n.ui_group_name),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(l10n.ui_cancel),
            ),
            FilledButton(
              onPressed: () {
                final path = pathController.text.trim();
                final name = nameController.text.trim();
                if (path.isEmpty) {
                  ScaffoldMessenger.of(ctx).showSnackBar(
                    SnackBar(content: Text(l10n.msg_please_enter_path)),
                  );
                  return;
                }
                if (name.isEmpty) {
                  ScaffoldMessenger.of(ctx).showSnackBar(
                    SnackBar(content: Text(l10n.msg_please_enter_name)),
                  );
                  return;
                }
                String? group;
                if (selectedGroup == newGroupValue) {
                  group = newGroupController.text.trim();
                  if (group.isEmpty) {
                    ScaffoldMessenger.of(ctx).showSnackBar(
                      SnackBar(content: Text(l10n.msg_please_enter_group_name)),
                    );
                    return;
                  }
                } else {
                  group = selectedGroup;
                }
                Navigator.pop(ctx, FavoriteEditResult(path, name, group));
              },
              style: FilledButton.styleFrom(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              child: Text(l10n.ui_save),
            ),
          ],
        ),
      ),
    );
  }
}

/// Edit favorites returned results
class FavoriteEditResult {
  final String path;
  final String name;
  final String? group;
  FavoriteEditResult(this.path, this.name, this.group);
}

class ActionItem {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool destructive;
  /// When false, the button is grayed out and cannot be clicked (actions that are not applicable to
  /// the current entry, such as encryption/favorites/sharing of zip:// entries, etc.) to prevent
  /// users from mistaking it as a bug if there is no response when clicking.
  final bool enabled;
  const ActionItem({
    required this.icon,
    required this.label,
    required this.onTap,
    this.destructive = false,
    this.enabled = true,
  });
}

class ActionGridSheet {
  static Future<void> show(
    BuildContext context, {
    String? title,
    required List<ActionItem> items,
  }) {
    final theme = Theme.of(context);
    final int cols = items.length > 8 ? 4 : 3;
    return showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        return Container(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.85,
          ),
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          ),
          child: SafeArea(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Center(
                    child: Container(
                      width: 38,
                      height: 4,
                      margin: const EdgeInsets.only(top: 12, bottom: 8),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.onSurface.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  if (title != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                      child: Text(
                        title,
                        style: theme.textTheme.titleMedium,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  if (title != null)
                    Divider(height: 1, thickness: 1, color: theme.colorScheme.onSurface.withValues(alpha: 0.1)),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
                    child: GridView.count(
                      crossAxisCount: cols,
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      childAspectRatio: 0.92,
                      mainAxisSpacing: 4,
                      crossAxisSpacing: 4,
                      children: items
                          .map((a) => _ActionGridTile(item: a, theme: theme))
                          .toList(),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ActionGridTile extends StatelessWidget {
  final ActionItem item;
  final ThemeData theme;
  const _ActionGridTile({required this.item, required this.theme});

  @override
  Widget build(BuildContext context) {
    // Grayed out: icons and text are reduced in opacity and become unresponsive when clicked (the panel does not close)
    final disabled = !item.enabled;
    final color = item.destructive
        ? theme.colorScheme.error
        : theme.colorScheme.primary;
    final labelColor = item.destructive
        ? theme.colorScheme.error
        : theme.colorScheme.onSurface;
    return Opacity(
      opacity: disabled ? 0.38 : 1.0,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: disabled ? null : () {
          Navigator.pop(context);
          item.onTap();
        },
      child: Column(
        mainAxisAlignment: MainAxisAlignment.start,
        children: [
          Icon(item.icon, size: 26, color: color),
          const SizedBox(height: 6),
          Expanded(
            child: Align(
              alignment: Alignment.topCenter,
              child: Text(
                item.label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: labelColor,
                ),
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ],
      ),
      ),
    );
  }
}

class FileActionSheet {
  static Future<void> show(
    BuildContext context,
    Function(String) onAction, {
    bool isArchive = false,
    bool showShare = false,
    bool showInLocation = false,
    bool openWith = false,
    bool showSetAsHome = false,
    bool isCurrentHome = false,
    String? filePath,
    bool isEncrypted = false,
    bool isPinned = false,
  }) {
    // Entries in zip (zip:// virtual path): "Compression" loses meaning after v2 write capability comes online
    // (Nested compression will generate ghost packages), replace it with "Extract the current entry" to the real directory where the zip is located;
    // The decompression items in the top isArchive are duplicated with the replaced decompression items and are hidden together.
    //
    // Implemented and available write actions: copy/cut/delete/rename/extract (take zip rewriting)
    // link); other actions (set as homepage/show in location/open method/encrypted/top/favorites/properties/share)
    // Only the real file system path is taken into account, and the zip:// virtual path is invalid - all are grayed out and cannot be clicked.
    // Prevent users from mistaking unresponsive clicks as bugs.
    final isZipEntry = filePath?.startsWith('zip://') ?? false;
    // Only local.apk files show "Clone to clone": entries in remote/encrypted/zip cannot be directly pm install
    // (The path starts with / to exclude virtual paths such as zip://, remote://, cryptremote://, etc.).
    final isLocalApk = filePath != null &&
        filePath.startsWith('/') &&
        ApkInstallerService.isApk(filePath);
    final items = <ActionItem>[
      if (isArchive && !isZipEntry)
        ActionItem(
          icon: Broken.archive,
          label: L10n.of(context).ui_extract,
          onTap: () => onAction('extract'),
        ),
      ActionItem(
        icon: Broken.document_copy,
        label: L10n.of(context).ui_copy,
        onTap: () => onAction('copy'),
      ),
      ActionItem(
        icon: Broken.scissor,
        label: L10n.of(context).ui_cut,
        onTap: () => onAction('cut'),
      ),
      ActionItem(
        icon: Broken.trash,
        label: L10n.of(context).ui_delete,
        destructive: true,
        onTap: () => onAction('delete'),
      ),
      ActionItem(
        icon: Broken.edit,
        label: L10n.of(context).msgc8ce4b36,
        onTap: () => onAction('rename'),
      ),
      // The order is consistent with the category page: the position of the category page is "Show in location", and the corresponding position of the browsing page is "Set as homepage"
      if (showSetAsHome)
        ActionItem(
          icon: isCurrentHome ? Icons.home_outlined : Broken.home_2,
          label: isCurrentHome
              ? L10n.of(context).ui_cancel_set_as_home
              : L10n.of(context).ui_set_as_home,
          onTap: () => onAction(isCurrentHome ? 'clear_home' : 'set_as_home'),
          enabled: !isZipEntry,
        ),
      if (showInLocation)
        ActionItem(
          icon: Broken.folder_open,
          label: L10n.of(context).msgcd8264f1,
          onTap: () => onAction('show_in_location'),
          enabled: !isZipEntry,
        ),
      if (openWith)
        ActionItem(
          icon: Broken.eye,
          label: L10n.of(context).msg2a4cfb07,
          onTap: () => onAction('open_with'),
          enabled: !isZipEntry,
        ),
      // APK Unique action: Clone application (change the package name, repackage, and coexist in multiple applications, see AppCloneFlow)
      if (isLocalApk)
        ActionItem(
          icon: Broken.copy,
          label: L10n.of(context).ui_clone_menu,
          onTap: () => onAction('app_clone'),
        ),
      // Entries in the compressed package: compression → decompression (extractZipEntriesToParent); ordinary entries: compression
      isZipEntry
          ? ActionItem(
              icon: Broken.archive,
              label: L10n.of(context).ui_extract,
              onTap: () => onAction('extract'),
            )
          : ActionItem(
              icon: Broken.box_add,
              label: L10n.of(context).ui_compress,
              onTap: () => onAction('archive'),
            ),
      if (filePath != null)
        ActionItem(
          icon: isEncrypted ? Broken.unlock : Broken.lock,
          label: isEncrypted
              ? L10n.of(context).crypt_action_decrypt
              : L10n.of(context).vault_action_encrypt,
          onTap: () => onAction(isEncrypted ? 'decrypt' : 'encrypt'),
          enabled: !isZipEntry,
        ),
      ActionItem(
        icon: Icons.push_pin,
        label: isPinned
            ? L10n.of(context).ui_unpin
            : L10n.of(context).ui_pin_to_top,
        onTap: () => onAction(isPinned ? 'unpin' : 'pin_to_top'),
        enabled: !isZipEntry,
      ),
      ActionItem(
        icon: Broken.folder_favorite,
        label: L10n.of(context).ui_favorite,
        onTap: () => onAction('favorite'),
        enabled: !isZipEntry,
      ),
      ActionItem(
        icon: Broken.info_circle,
        label: L10n.of(context).ui_properties,
        onTap: () => onAction('properties'),
        enabled: !isZipEntry,
      ),
      if (showShare)
        ActionItem(
          icon: Icons.share_outlined,
          label: L10n.of(context).ui_share,
          onTap: () => onAction('share'),
          enabled: !isZipEntry,
        ),
    ];
    return ActionGridSheet.show(
      context,
      items: items,
      title: filePath != null ? p.basename(filePath) : null,
    );
  }
}

/// "Preview of items to be deleted" in the deletion confirmation dialog: icon + file name, height
/// adapts to the number of items.
///
/// Height algorithm: number of visible rows = min(number of rows,
/// [FileActionDialogs.maxVisibleRows]), the excess number of rows will be scrolled **inside** the
/// preview area; if there are still entries that have been merged due to exceeding the upper limit,
/// a new row of "N items more" will be added at the end and occupy one row height. In this way,
/// when there is one file, it will be a compact line of strips, and when there are dozens of files,
/// it will be a scrollable list with a height of five screens, without pushing the dialog box off
/// the screen.
class _DeleteItemsPreview extends StatelessWidget {
  const _DeleteItemsPreview({required this.items});

  final DeleteConfirmItems items;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final hidden = items.hiddenCount;
    final rows = items.items.length > FileActionDialogs.maxVisibleRows
        ? FileActionDialogs.maxVisibleRows
        : items.items.length;
    // "There are N items more" is also calculated based on one row to prevent it from pushing the list out of constraints.
    final visibleRows = rows + (hidden > 0 ? 1 : 0);
    // The height is adaptive according to the number of items, but **take another upper limit of screen height**: the content of AlertDialog will not automatically
    // Scroll (Flutter’s official comment clearly states that “If there is a risk that you can’t let it go, you should cover it yourself.
    // "SingleChildScrollView"), 6 lines + title + checkbox + button on the small screen will
    // The dialog box pops off the screen. The upper limit is 40% of the screen height, and the excess lines are scrolled inside the preview area.
    final targetHeight = visibleRows * FileActionDialogs.previewRowExtent;
    final screenCap = MediaQuery.sizeOf(context).height * 0.4;
    final maxHeight = targetHeight <= screenCap ? targetHeight : screenCap;
    return Container(
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceVariant.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: theme.colorScheme.outline.withValues(alpha: 0.12),
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final item in items.items) _DeleteItemRow(item: item),
              if (hidden > 0)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 15,
                  ),
                  child: Text(
                    l10n.ui_delete_more_items(hidden),
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Single line in the preview area: icons colored by type on the left, file names on the right
/// (extremely long ones omitted).
class _DeleteItemRow extends StatelessWidget {
  const _DeleteItemRow({required this.item});

  final DeleteConfirmItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // The directories use theme-colored folders; files are determined by the extension of FileUtils.
    // It has the same origin as the list page icon (users can click on it when they see the dialog).
    final icon = item.isDirectory
        ? Broken.folder
        : FileUtils.getIconForFile(item.name);
    final color = item.isDirectory
        ? theme.colorScheme.primary
        : FileUtils.getColorForFile(item.name, context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          Icon(icon, size: 20, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              item.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}
