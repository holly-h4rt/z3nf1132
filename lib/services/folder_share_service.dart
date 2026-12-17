import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'archive_service.dart';
import 'share_metadata_stripper.dart';

class FolderShareService {
  /// Share path list:
  /// - When all selected items support safe sharing (JPEG/PNG pictures, ZIP/PDF documents),
  /// First, the "Normal Sharing/Safe Sharing" option pops up;
  /// - In other cases (including other formats, folders, and mixed selections), share directly without dialogs.
  static Future<void> sharePaths(BuildContext context, List<String> paths) async {
    if (paths.isEmpty) return;

    if (_allStrippable(paths)) {
      final l10n = L10n.of(context);
      final mode = await showModalBottomSheet<String>(
        context: context,
        backgroundColor: Theme.of(context).colorScheme.surface,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.share_outlined),
                title: Text(
                  l10n.share_normal_share,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                subtitle: Text(l10n.share_normal_share_hint),
                onTap: () => Navigator.pop(ctx, 'normal'),
              ),
              const Divider(height: 1, indent: 16, endIndent: 16),
              ListTile(
                leading: const Icon(Icons.shield_outlined),
                title: Text(
                  l10n.share_safe_share,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                subtitle: Text(l10n.share_safe_share_hint),
                onTap: () => Navigator.pop(ctx, 'safe'),
              ),
            ],
          ),
        ),
      );
      if (mode == null) return; // User cancels sharing
      if (!context.mounted) return;
      await _sharePathsInternal(context, paths, stripMetadata: mode == 'safe');
      return;
    }

    await _sharePathsInternal(context, paths, stripMetadata: false);
  }

  /// Whether **all** items are safe to share.
  ///
  /// There is only one criterion [ShareMetadataStripper.isSupported] - "Does the menu provide this
  /// option?" and "Can it really be peeled off during execution?" are always the same answer, and
  /// there will be no unresponsiveness after clicking on the option.
  static bool _allStrippable(List<String> paths) {
    for (final path in paths) {
      if (FileSystemEntity.typeSync(path) != FileSystemEntityType.file) {
        return false;
      }
      if (!ShareMetadataStripper.isSupported(path)) return false;
    }
    return true;
  }

  static Future<void> _sharePathsInternal(
    BuildContext context,
    List<String> paths, {
    required bool stripMetadata,
  }) async {
    // Show a loading dialog since compression can take a while
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => Center(
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(24.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(),
                const SizedBox(height: 16),
                Text(
                  L10n.of(ctx).share_preparing_title,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                Text(
                  L10n.of(ctx).share_preparing_body,
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final filesToShare = <XFile>[];
    final tempZipFiles = <File>[];
    // Safely shared clean copies: one subdirectory per file (see _writeCleanCopy).
    // Only the "root directory" is recorded here so that it can be deleted in one go. **Do not add suffix to the file name to remove duplicates** - Disk file name
    // It is the name that the recipient sees.
    Directory? cleanRoot;
    var cleanSeq = 0;
    final failedToStrip = <String>[];

    try {
      final tempDir = Directory.systemTemp;

      for (final path in paths) {
        final type = FileSystemEntity.typeSync(path);
        if (type == FileSystemEntityType.file) {
          if (stripMetadata) {
            // Safe sharing: Write a "de-metadata copy" to a temporary file and never modify the original file.
            // When it cannot be peeled off (encrypted PDF, Zip64 compressed package, etc.) **return the original file** and record it,
            // Make it clear afterwards that silently treating it as "cleaned" is tantamount to deceiving users.
            cleanRoot ??= await Directory(
              p.join(tempDir.path, 'z3nf113_safe_share'),
            ).create(recursive: true);
            final cleanFile = await _writeCleanCopy(path, cleanRoot, cleanSeq);
            if (cleanFile != null) {
              cleanSeq++;
              filesToShare.add(XFile(cleanFile.path));
              continue;
            }
            failedToStrip.add(p.basename(path));
          }
          filesToShare.add(XFile(path));
        } else if (type == FileSystemEntityType.directory) {
          final folderName = p.basename(path);
          final tempZipName = '${folderName}_${DateTime.now().millisecondsSinceEpoch}';

          // Compress the folder using high-performance ArchiveService
          await ArchiveService.createArchive(
            sourcePaths: [path],
            destinationDir: tempDir.path,
            archiveName: tempZipName,
            format: 'zip',
            compressionLevel: 3, // Fast compression for quick sharing
            deleteSource: false,
            separateArchives: false,
          );

          final zipFile = File(p.join(tempDir.path, '$tempZipName.zip'));
          if (zipFile.existsSync()) {
            tempZipFiles.add(zipFile);
            filesToShare.add(XFile(zipFile.path));
          }
        }
      }

      // Close the loading dialog
      if (context.mounted) {
        Navigator.pop(context);
      }

      if (filesToShare.isNotEmpty) {
        await SharePlus.instance.share(ShareParams(files: filesToShare));
        if (failedToStrip.isNotEmpty && context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                L10n.of(context).share_safe_unsupported(failedToStrip.length),
              ),
            ),
          );
        }
      } else {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).share_nothing_found)),
          );
        }
      }
    } catch (e) {
      // Close the loading dialog if it's still showing
      if (context.mounted) {
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).share_prepare_error(e.toString()))),
        );
      }
    } finally {
      // Delete temp files after a delay so the share sheet can read them.
      // 2 minutes instead of 15 seconds: the receiving network (IM/network disk) gets content URI, and the large compressed package may
      // It takes a while to read, and if you delete it early, the other party will get half of the file.
      Future.delayed(const Duration(minutes: 2), () {
        for (final file in tempZipFiles) {
          try {
            if (file.existsSync()) {
              file.deleteSync();
            }
          } catch (_) {}
        }
        // The clean copies are all located under z3nf113_safe_share/<seq>/. It is cleanest to delete the entire root recursively.
        // (Deleting files one by one will leave a bunch of empty directories).
        try {
          final root = cleanRoot;
          if (root != null && root.existsSync()) {
            root.deleteSync(recursive: true);
          }
        } catch (_) {}
      });
    }
  }

  /// Generate a "metadata-removed copy" and write it into a temporary file (lossless, without
  /// modifying the original file).
  ///
  /// 🔴 The file name **must keep the original name**: Android side share_plus will only copy the
  /// file to `cacheDir/share_plus/<disk file name>` before sharing - its `Share.kt` **not read at all**
  /// `fileNameOverrides` transmitted from Dart side (12.0.2 actual test: Dart side inserts method
  /// channel, Kotlin side does not have this field at all) ⇒ **The name seen by the receiver is the
  /// disk file name**. Therefore, adding the `_clean` suffix to the copy is equivalent to renaming
  /// the file for the user. The other party will think that "this file has been modified/the image
  /// quality has been suppressed" - and the semantics of safe sharing is "the content is completely
  /// equivalent, only metadata is missing."
  ///
  /// Anti-collision car uses **subdirectory** (`<root>/<seq>/original name`) instead of changing the file
  /// name: multiple files with the same name in the same batch each occupy an exclusive sequence
  /// number directory, and the disk name can keep the original name (this is consistent with the
  /// behavior of ordinary sharing: when ordinary sharing encounters two files with the same name,
  /// they are also two `photo.jpg`).
  ///
  /// Returns null if stripping cannot be done safely (the caller returns the original file and
  /// informs the user).
  static Future<File?> _writeCleanCopy(
    String path,
    Directory root,
    int seq,
  ) async {
    try {
      final bytes = await File(path).readAsBytes();
      final cleaned = ShareMetadataStripper.strip(bytes, path);
      if (cleaned == null) return null;
      final dir = await Directory(
        p.join(root.path, '$seq'),
      ).create(recursive: true);
      final cleanFile = File(p.join(dir.path, p.basename(path)));
      await cleanFile.writeAsBytes(cleaned, flush: true);
      return cleanFile;
    } catch (_) {
      return null;
    }
  }
}
