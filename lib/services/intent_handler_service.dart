import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import '../providers/file_manager_provider.dart';

class IntentHandlerService {
  static const MethodChannel _channel = MethodChannel('com.n1g31.z3nf113/root_shizuku');

  /// Collapse the pages above the homepage to reveal the homepage (clear the interface before
  /// positioning/opening).
  ///
  /// Must use `rootNavigator: true`: If the context given by the caller is the root Navigator's own
  /// context, the non-root `Navigator.of` will not be able to get the NavigatorState (returns null
  /// under release), `popUntil` is a direct null pointer - if the link is broken here, "the
  /// compressed package has been loaded into the browsing page, but the interface is still stuck on
  /// the category page".
  static void _popToHome(BuildContext context) {
    Navigator.of(
      context,
      rootNavigator: true,
    ).popUntil((route) => route.isFirst);
  }

  // Registry to map resolved local cache paths back to their original content:// URIs
  static final Map<String, String> _resolvedUris = {};

  /// Checks if a cache path was resolved from a content URI.
  static bool isIncomingCacheFile(String cachePath) {
    return _resolvedUris.containsKey(cachePath);
  }

  /// Gets the original content URI associated with a cache path, if any.
  static String? getOriginalUri(String cachePath) {
    return _resolvedUris[cachePath];
  }

  /// Resolves an incoming intent path (handling content:// URIs) and opens the file.
  ///
  /// [rawPath] is the **original URI** for external sharing (content:// or direct file path).
  /// Path decision (with native resolveContentUri):
  /// · Parse to a readable real path ⇒ Do not copy, use it directly (normal directory "Open/Open location"
  /// all point to the original position);
  /// ·Resolved to real path but not readable (restricted directory, typical Android/data - FUSE pair
  /// MANAGE_EXTERNAL_STORAGE Same interception) ⇒ "Location" still locates the original directory
  /// (The browsing layer has its own restricted directory channel); "Open" is copied into the cache and then opened;
  /// · Unable to parse (private providers such as WhatsApp) ⇒ Copy into cache and disable "location".
  static Future<void> handleIncomingIntent(BuildContext context, String rawPath) async {
    if (rawPath.isEmpty) return;

    String targetPath = rawPath;
    bool isCache = false;
    // The real path exists but is currently unreadable (restricted directory). Only meaningful for content:// parsing results.
    bool restricted = false;
    // Original URI for restricted directory sharing: "Open" is used when copying on demand.
    String? sourceUri;

    if (rawPath.startsWith('file://')) {
      // file:// URI (commonly used by file managers such as ES): Just restore it to the real path without copying.
      // If you do not restore it, `File(path).existsSync()` will always be false and the compressed package cannot be entered.
      // When browsing the zip:// virtual view of the page, ordinary files will also show "file not found".
      final decoded = Uri.tryParse(rawPath)?.toFilePath() ?? '';
      if (decoded.isNotEmpty) targetPath = decoded;
    } else if (rawPath.startsWith('content://')) {
      sourceUri = rawPath;
      try {
        final result = await _channel.invokeMethod('resolveContentUri', {'uri': rawPath});
        if (result != null && result['success'] == true) {
          final path = result['path'] as String;
          isCache = result['isCache'] as bool? ?? true;
          restricted = result['restricted'] as bool? ?? false;
          if (isCache) {
            // It is only registered when copied to the application private cache to facilitate subsequent writing back to the original content URI
            _resolvedUris[path] = rawPath;
          }
          targetPath = path;
        }
      } on PlatformException catch (e) {
        debugPrint('Error resolving content URI: $e');
        if (!context.mounted) return;
        final l10n = L10n.of(context);
        if (e.code == 'NO_PERMISSION') {
          await showDialog<void>(
            context: context,
            barrierDismissible: false,
            builder: (ctx) => AlertDialog(
              title: Text(l10n.share_permission_title),
              content: Text(l10n.share_permission_message),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(l10n.ui_confirm),
                ),
              ],
            ),
          );
        } else {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(L10n.of(context).e7(e))));
        }
        return;
      } catch (e) {
        debugPrint('Error resolving content URI: $e');
        if (context.mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(L10n.of(context).e7(e))));
        }
        return;
      }
    }

    if (!context.mounted) return;
    final provider = context.read<FileManagerProvider>();

    // "Open file location" is only allowed when the original real path of the file is parsed;
    // Files copied to cache (e.g. private content providers such as WhatsApp) do not have a user-accessible original location, disable this option
    final canLocate = !isCache;

    final choice = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        final l10n = L10n.of(ctx);
        return AlertDialog(
          title: Text(l10n.open_with_title),
          actionsAlignment: MainAxisAlignment.start,
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('open'),
              child: Text(l10n.open_file),
            ),
            TextButton(
              onPressed: canLocate ? () => Navigator.of(ctx).pop('location') : null,
              child: Text(l10n.open_in_location),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('cancel'),
              child: Text(l10n.ui_cancel),
            ),
          ],
        );
      },
    );

    // The following uses context after await, and first makes mounted guard to eliminate cross-gap warnings.
    if (!context.mounted) return;
    if (choice == null || choice == 'cancel') return;

    // Select "Open file location": jump back to the homepage and switch to the browsing page, locate and highlight the file.
    // Restricted directories (restricted) also allow: the browsing layer has its own access channel to Android/data, etc.,
    // As long as the real path is parsed, it will be located; only those copied into the cache (without the original location) are disabled.
    if (choice == 'location' && canLocate) {
      final lastSlash = targetPath.lastIndexOf('/');
      final parentPath = lastSlash > 0 ? targetPath.substring(0, lastSlash) : targetPath;
      provider.setPendingBrowseNavigation(parentPath, [targetPath]);
      provider.setNavigateToBrowseTab(true);
      _popToHome(context);
      return;
    }

    // Select "Open" (or fall back to open directly if it cannot be positioned).
    // Restricted directory: FUSE Even MANAGE_EXTERNAL_STORAGE is blocked, direct reading will fail——
    // Copy it into the cache first and then open it (register the writeback mapping, and you can save it back to the original URI after editing).
    if (restricted && sourceUri != null) {
      try {
        final result = await _channel.invokeMethod('copyContentUriToCache', {
          'uri': sourceUri,
        });
        if (result != null && result['success'] == true) {
          final cachePath = result['path'] as String;
          _resolvedUris[cachePath] = sourceUri;
          targetPath = cachePath;
        }
      } on PlatformException catch (e) {
        debugPrint('Error copying restricted file to cache: $e');
        if (!context.mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(L10n.of(context).e7(e))));
        return;
      }
    }

    if (!context.mounted) return;
    if (provider.hasNativeViewer(targetPath)) {
      await provider.openFileNatively(context, targetPath);
    } else {
      await provider.openFile(context, targetPath);
    }
  }

  /// Writes edited file contents back to the original content URI.
  static Future<bool> saveContentUriFile(String cachePath, String content) async {
    final originalUri = _resolvedUris[cachePath];
    if (originalUri == null) return false;

    try {
      final bool? success = await _channel.invokeMethod<bool>('writeContentUri', {
        'uri': originalUri,
        'content': content,
      });
      return success ?? false;
    } catch (e) {
      debugPrint('Error saving to content URI: $e');
      return false;
    }
  }
}
