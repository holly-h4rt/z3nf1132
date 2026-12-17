import 'package:flutter/material.dart';

import '../../core/utils.dart';
import '../../l10n/generated/app_localizations.dart';
import '../../services/install_status_service.dart';

/// "Installed / Not installed" badge below the icon of a package (APK / XAPK / APKS / APKM / AAB).
///
/// Rendering rules:
/// - Not a package / remote file / encrypted file → not rendered (no placeholder);
/// - Native query has not returned, or cannot be determined (corrupt package, unknown container) → not rendered (leave blank to avoid briefly flashing a wrong value);
/// - Installed → solid green badge; not installed → neutral outlined badge.
///
/// The same [path] built multiple times within one frame registers only one query (see [InstallStatusCache]).
class InstallStatusBadge extends StatelessWidget {
  /// Absolute file path (remote paths start with `remote://` and are skipped).
  final String path;

  /// File size and modification time participate in the "fingerprint": the file is re-queried automatically after replacement.
  final int size;
  final int modifiedMs;

  /// Keeps the icon scale consistent with the containing list / grid.
  final double scale;

  /// Compact mode (narrow entries such as dual-pane): smaller font size and padding.
  final bool compact;

  /// Width limit (usually the icon width). When provided, the badge is constrained to this width (scaled down as a whole if needed),
  /// preventing long texts such as German / Russian from widening the icon column on the left of the list and squeezing out file names.
  final double? maxWidth;

  const InstallStatusBadge({
    super.key,
    required this.path,
    required this.size,
    required this.modifiedMs,
    this.scale = 1.0,
    this.compact = false,
    this.maxWidth,
  });

  @override
  Widget build(BuildContext context) {
    if (!FileUtils.isInstallPackage(path)) return const SizedBox.shrink();
    if (path.startsWith('remote://') || path.startsWith('cryptremote://')) {
      return const SizedBox.shrink();
    }
    InstallStatusCache.instance.request(path, size, modifiedMs);
    return ValueListenableBuilder<int>(
      valueListenable: InstallStatusCache.instance.revision,
      builder: (context, _, __) {
        final installed = InstallStatusCache.instance.statusOf(
          path,
          size,
          modifiedMs,
        );
        if (installed == null) return const SizedBox.shrink();

        final l10n = L10n.of(context);
        final theme = Theme.of(context);
        final textScale = 1 + (scale - 1) * 0.3;
        final fontSize = (compact ? 9.0 : 10.0) * textScale;
        final bg = installed
            ? const Color(0xFF2E7D32)
            : theme.colorScheme.surfaceContainerHighest;
        final fg = installed
            ? Colors.white
            : theme.colorScheme.onSurfaceVariant;

        final pill = Container(
          padding: EdgeInsets.symmetric(
            horizontal: (compact ? 4.0 : 5.0) * textScale,
            vertical: 1,
          ),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(4),
            border: installed
                ? null
                : Border.all(
                    color: theme.dividerColor.withValues(alpha: 0.5),
                    width: 0.5,
                  ),
          ),
          child: Text(
            installed
                ? l10n.install_status_installed
                : l10n.install_status_not_installed,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: fg,
              fontSize: fontSize,
              height: 1.15,
              fontWeight: FontWeight.w600,
            ),
          ),
        );

        final w = maxWidth;
        if (w == null) return pill;
        return SizedBox(
          width: w,
          child: Center(
            child: FittedBox(fit: BoxFit.scaleDown, child: pill),
          ),
        );
      },
    );
  }
}
