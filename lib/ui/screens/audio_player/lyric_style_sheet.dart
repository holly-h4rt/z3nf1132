import 'package:flutter/material.dart';

import '../../../services/lyric_animation_style.dart';
import '../../../services/preferences_service.dart';
import '../../../l10n/generated/app_localizations.dart';
import 'lyric_style_dropdown.dart';

/// Lyrics animation style **direct selection dialog** (exclusively for lyrics settings page).
///
/// The difference from [showLyricStyleSheet]: There is also a drop-down box embedded in the bottom
/// dialog, which requires clicking twice to select a style; this dialog directly tiles all 11
/// items, and clicking one item will select and close it - one less step.
///
/// Width **fills screen**: `showDialog`'s `insetPadding` zeroed + `Dialog.margin` zeroed. 11 items
/// may exceed viewable height on short screens, the list package scrolls in `Flexible`. When
/// selected, it is persisted and notified to the caller to refresh via [onSelected].
Future<void> showLyricStyleDialog(
  BuildContext context, {
  required LyricAnimationStyle current,
  required ValueChanged<LyricAnimationStyle> onSelected,
}) {
  final l10n = L10n.of(context);
  return showDialog<void>(
    context: context,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      final isDark = theme.brightness == Brightness.dark;
      final surface = isDark
          ? const Color(0xFF1E1E2E)
          : theme.colorScheme.surface;
      final titleColor = isDark ? Colors.white : theme.colorScheme.onSurface;
      var selected = current;

      return StatefulBuilder(
        builder: (ctx, setDialog) {
          return Dialog(
            insetPadding: EdgeInsets.zero,
            elevation: 0,
            backgroundColor: surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            child: SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 14, 12, 4),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.animation_rounded,
                          color: Colors.deepPurpleAccent,
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            l10n.lyric_animation_style,
                            style: TextStyle(
                              color: titleColor,
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: MaterialLocalizations.of(
                            ctx,
                          ).closeButtonLabel,
                          icon: Icon(
                            Icons.close_rounded,
                            color: titleColor.withValues(alpha: 0.6),
                            size: 20,
                          ),
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                  ),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      padding: const EdgeInsets.only(bottom: 8),
                      children: [
                        for (final s in kLyricStyleDisplayOrder)
                          ListTile(
                            leading: Icon(
                              lyricStyleIcon(s),
                              size: 20,
                              color: s == selected
                                  ? Colors.deepPurpleAccent
                                  : titleColor.withValues(alpha: 0.6),
                            ),
                            title: Text(
                              lyricStyleName(l10n, s),
                              style: TextStyle(
                                fontSize: 13.5,
                                color: s == selected
                                    ? Colors.deepPurpleAccent
                                    : titleColor,
                                fontWeight: s == selected
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                            trailing: s == selected
                                ? const Icon(
                                    Icons.check_circle_rounded,
                                    color: Colors.deepPurpleAccent,
                                    size: 20,
                                  )
                                : null,
                            onTap: () {
                              setDialog(() => selected = s);
                              PreferencesService.saveLyricAnimationStyleName(
                                s.name,
                              );
                              onSelected(s);
                              Navigator.pop(ctx);
                            },
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    },
  );
}

/// Lyric animation style selection dialog (drop-down box radio selection).
///
/// The three-dot menu on the play page, lyrics settings page, and full-screen lyrics page share the
/// same dialog; it is persisted immediately after selection, and the caller is notified to refresh
/// the local state through the [onSelected] callback.
///
/// ⚠️ The form has been changed to **drop-down box** (consistent with the "Sound Effects and
/// Equalizer" page): the collapsed state only displays the currently selected style. Click to
/// expand all 11 items, and they will automatically collapse after selection. The early version
/// used `Column(mainAxisSize.min)` to tile 11 ListTiles, which would inevitably overflow on the
/// phone, and the newly added fade/slide/rotate/zoom/wave was directly squeezed out of the screen
/// ("the style list in the upper right corner is not fully displayed in full screen"). The
/// drop-down box naturally only occupies one line and will not overflow any screen.
///
/// **Do not close the dialog** after selection: Style is a visual preference that takes effect
/// immediately. You can continuously compare several styles by staying in place; click on the blank
/// space or slide down to close.
Future<void> showLyricStyleSheet(
  BuildContext context, {
  required LyricAnimationStyle current,
  required ValueChanged<LyricAnimationStyle> onSelected,
}) {
  final l10n = L10n.of(context);
  return showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) {
      final theme = Theme.of(ctx);
      final isDark = theme.brightness == Brightness.dark;
      final surface = isDark
          ? const Color(0xFF1E1E2E)
          : theme.colorScheme.surface;
      final titleColor = isDark ? Colors.white : theme.colorScheme.onSurface;
      var selected = current;

      return StatefulBuilder(
        builder: (ctx, setSheet) {
          return SafeArea(
            child: Container(
              decoration: BoxDecoration(
                color: surface,
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(24),
                ),
              ),
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.animation_rounded,
                        color: Colors.deepPurpleAccent,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        l10n.lyric_animation_style,
                        style: TextStyle(
                          color: titleColor,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        tooltip: MaterialLocalizations.of(ctx).closeButtonLabel,
                        icon: Icon(
                          Icons.close_rounded,
                          color: titleColor.withValues(alpha: 0.6),
                          size: 20,
                        ),
                        onPressed: () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  LyricStyleDropdown(
                    value: selected,
                    isDark: isDark,
                    foreground: titleColor,
                    onChanged: (style) {
                      setSheet(() => selected = style);
                      PreferencesService.saveLyricAnimationStyleName(
                        style.name,
                      );
                      onSelected(style);
                    },
                  ),
                ],
              ),
            ),
          );
        },
      );
    },
  );
}
