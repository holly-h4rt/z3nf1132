import 'package:flutter/material.dart';

import '../../../l10n/generated/app_localizations.dart';
import '../../../services/lyric_animation_style.dart';

/// Lyrics animation style: icon (the three entrances are unified to avoid hard coding of each).
IconData lyricStyleIcon(LyricAnimationStyle style) {
  switch (style) {
    case LyricAnimationStyle.mixed:
      return Icons.shuffle_rounded;
    case LyricAnimationStyle.classic:
      return Icons.music_note_rounded;
    case LyricAnimationStyle.typewriter:
      return Icons.keyboard_rounded;
    case LyricAnimationStyle.meteor:
      return Icons.rocket_launch_rounded;
    case LyricAnimationStyle.pv:
      return Icons.bolt_rounded;
    case LyricAnimationStyle.echo:
      return Icons.blur_on_rounded;
    case LyricAnimationStyle.drop:
      return Icons.south_rounded;
    case LyricAnimationStyle.burst:
      return Icons.open_in_full_rounded;
    case LyricAnimationStyle.cube:
      return Icons.threed_rotation;
    case LyricAnimationStyle.punch:
      return Icons.flare_rounded;
    case LyricAnimationStyle.wave:
      return Icons.water_rounded;
  }
}

/// The localized name of the style.
String lyricStyleName(L10n l10n, LyricAnimationStyle style) {
  switch (style) {
    case LyricAnimationStyle.mixed:
      return l10n.lyric_style_mixed;
    case LyricAnimationStyle.classic:
      return l10n.lyric_style_classic;
    case LyricAnimationStyle.typewriter:
      return l10n.lyric_style_typewriter;
    case LyricAnimationStyle.meteor:
      return l10n.lyric_style_meteor;
    case LyricAnimationStyle.pv:
      return l10n.lyric_style_pv;
    case LyricAnimationStyle.echo:
      return l10n.lyric_style_echo;
    case LyricAnimationStyle.drop:
      return l10n.lyric_style_drop;
    case LyricAnimationStyle.burst:
      return l10n.lyric_style_burst;
    case LyricAnimationStyle.cube:
      return l10n.lyric_style_cube;
    case LyricAnimationStyle.punch:
      return l10n.lyric_style_punch;
    case LyricAnimationStyle.wave:
      return l10n.lyric_style_wave;
  }
}

/// A one-sentence description of the style (the currently selected item is displayed below the
/// drop-down box).
String lyricStyleDesc(L10n l10n, LyricAnimationStyle style) {
  switch (style) {
    case LyricAnimationStyle.mixed:
      return l10n.lyric_style_mixed_desc;
    case LyricAnimationStyle.classic:
      return l10n.lyric_style_classic_desc;
    case LyricAnimationStyle.typewriter:
      return l10n.lyric_style_typewriter_desc;
    case LyricAnimationStyle.meteor:
      return l10n.lyric_style_meteor_desc;
    case LyricAnimationStyle.pv:
      return l10n.lyric_style_pv_desc;
    case LyricAnimationStyle.echo:
      return l10n.lyric_style_echo_desc;
    case LyricAnimationStyle.drop:
      return l10n.lyric_style_drop_desc;
    case LyricAnimationStyle.burst:
      return l10n.lyric_style_burst_desc;
    case LyricAnimationStyle.cube:
      return l10n.lyric_style_cube_desc;
    case LyricAnimationStyle.punch:
      return l10n.lyric_style_punch_desc;
    case LyricAnimationStyle.wave:
      return l10n.lyric_style_wave_desc;
  }
}

/// The display order of the "Lyrics Animation Style" menu: the blending mode comes first (default
/// style, the most expressive, and the most commonly selected by users), and the rest follow in the
/// order defined by the enumeration. It only affects the order of menu display and does not affect
/// enumeration definition and persistence (access by name).
const List<LyricAnimationStyle> kLyricStyleDisplayOrder = [
  LyricAnimationStyle.mixed,
  LyricAnimationStyle.classic,
  LyricAnimationStyle.typewriter,
  LyricAnimationStyle.meteor,
  LyricAnimationStyle.pv,
  LyricAnimationStyle.echo,
  LyricAnimationStyle.drop,
  LyricAnimationStyle.burst,
  LyricAnimationStyle.cube,
  LyricAnimationStyle.punch,
  LyricAnimationStyle.wave,
];

/// Lyric animation style drop-down box (same look and feel as the drop-down box on the "Sound
/// Effects and Equalizer" page).
///
/// The collapsed state **only displays the currently selected style** (icon + name), click to
/// expand all 11 items; after selection, the drop-down menu automatically collapses, and the
/// collapsed state immediately changes to the new style + the description text below is refreshed
/// simultaneously. Replacing the early "11 ListTile tiles" - that form will inevitably overflow on
/// any phone, and the new 5 styles will be squeezed out of the screen.
class LyricStyleDropdown extends StatelessWidget {
  final LyricAnimationStyle value;
  final ValueChanged<LyricAnimationStyle> onChanged;

  /// Dark panel (0xFF1E1E2E series) or follow the theme (light color).
  final bool isDark;

  /// Panel foreground color (title/collapse text).
  final Color foreground;

  /// Accent colors (icons and selections).
  final Color accent;

  const LyricStyleDropdown({
    super.key,
    required this.value,
    required this.onChanged,
    required this.isDark,
    required this.foreground,
    this.accent = Colors.deepPurpleAccent,
  });

  /// The background color of the drop-down panel/collapsed state: the dark panel uses a level
  /// slightly lighter than the container, and the light color uses the theme container color.
  Color get _fieldColor =>
      isDark ? const Color(0xFF2A2A3E) : const Color(0x14000000);

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: _fieldColor,
            borderRadius: BorderRadius.circular(12),
          ),
          child: DropdownButton<LyricAnimationStyle>(
            value: value,
            isExpanded: true,
            // Consistent with the equalizer drop-down box: no underline, the menu background color is the same as the collapsed state.
            underline: const SizedBox.shrink(),
            dropdownColor: isDark ? const Color(0xFF2A2A3E) : null,
            iconEnabledColor: foreground.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(16),
            style: TextStyle(color: foreground, fontSize: 13),
            // 11 items will exceed the screen when expanded on a short screen ⇒ The height limit is scrolled inside the frame.
            // 380dp can see 7~8 items at the same time, and you can reach "ripple floating" by scrolling.
            menuMaxHeight: 380,
            selectedItemBuilder: (ctx) => [
              // Render in presentation order (blend mode first)
              for (final s in kLyricStyleDisplayOrder)
                Row(
                  children: [
                    Icon(lyricStyleIcon(s), size: 18, color: accent),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        lyricStyleName(l10n, s),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          color: foreground,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
            ],
            items: [
              // Same order as selectedItemBuilder (mixed mode first)
              for (final s in kLyricStyleDisplayOrder)
                DropdownMenuItem<LyricAnimationStyle>(
                  value: s,
                  child: Row(
                    children: [
                      Icon(
                        lyricStyleIcon(s),
                        size: 18,
                        color: s == value
                            ? accent
                            : foreground.withValues(alpha: 0.6),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          lyricStyleName(l10n, s),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            color: s == value ? accent : foreground,
                            fontWeight: s == value
                                ? FontWeight.w700
                                : FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            onChanged: (s) {
              if (s == null || s == value) return;
              onChanged(s);
            },
          ),
        ),
        const SizedBox(height: 8),
        // Description of selected items: Style differences are conveyed through text descriptions, and the collapsed state must also be visible.
        Text(
          lyricStyleDesc(l10n, value),
          style: TextStyle(
            fontSize: 11.5,
            height: 1.35,
            color: foreground.withValues(alpha: 0.55),
          ),
        ),
      ],
    );
  }
}
