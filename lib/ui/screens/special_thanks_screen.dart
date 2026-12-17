import 'package:flutter/material.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

/// "Special Thanks" page.
///
/// The nickname is the identity information (the name of the tipper/feedbacker) as recorded in the
/// original text, and is deliberately not included in l10n**; only the title and the explanatory
/// text of each section are available in multiple languages (see arb's `ui_special_thanks_*` /
/// `thanks_*` series keys).
class SpecialThanksScreen extends StatelessWidget {
  const SpecialThanksScreen({super.key});

  /// Rewards (in order of acknowledgment, as recorded in the original text).
  static const List<String> _donors = [
    '𝗖𝗵𝗲𝗻𝗴𝗵𝘂𝗮',
    'Blanket Level-1 Shelter',
    'Monsoon',
    'Once Upon a Mountain',
    'Wanderer',
    'Nowhere to Rest',
    'No Rush, Right?',
  ];

  /// Users who provide suggestions and feedback (the app is merged with GitHub Issues, and channels
  /// are no longer distinguished; the original nickname is recorded). 'KamrulShahed' The last one
  /// is the proposer of issue #40 "Adopting an open source scanner"; the last two are contributors
  /// of feedback and dual routing patch for issue #83.
  static const List<String> _feedback = [
    '𝗖𝗵𝗲𝗻𝗴𝗵𝘂𝗮',
    'Crossing the Line',
    'YC Yingchen',
    'Kiwi',
    'Big Hand, Little Hand',
    'Red Panda [Self-Respect 0%]',
    'SAS',
    'Dr. Homi J. Bhabha',
    'sky',
    'Aps',
    'Oxlne',
    'Jankst',
    'Guardian of Skalitz',
    'KamrulShahed',
    '0xlne',
    'SASlobby93',
    'aand1015',
    'LorianL98',
    'qwertti123',
    'zhnfe',
    'ninosandzak',
    'Rorschach1010',
    'Luke040189',
    'Smack You a Kiss',
  ];

  /// The user who designed the icon for this application. The original nickname is
  /// transliterated; the decorative symbols (✿҉) are preserved.
  static const List<String> _iconDesign = ['Yilinlu ✿҉'];

  /// The core open source components used in this project (in no particular order).
  static const List<String> _openSource = [
    'Senzme/NFile — The starting point for forking this project',
    'media_kit (mpv) — audio and video playback engine',
    'audio_service — background playback and system media sessions',
    'on_audio_query — media library query',
    'dartssh2 — SFTP protocol implementation',
    'Syncfusion — PDF / Office document rendering',
    'flutter_secure_storage — Secure storage of credentials',
  ];

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(
          l10n.ui_special_thanks_title,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
        children: [
          _section(
            context,
            title: l10n.thanks_donors_section,
            note: l10n.thanks_donors_note,
            names: _donors,
            highlight: true,
          ),
          _section(
            context,
            title: l10n.thanks_author_section,
            note: l10n.thanks_author_note,
            names: const ['Senzme (github.com/Senzme/NFile)'],
          ),
          _section(
            context,
            title: l10n.thanks_icon_section,
            note: l10n.thanks_icon_note,
            names: _iconDesign,
          ),
          _section(
            context,
            title: l10n.thanks_opensource_section,
            note: l10n.thanks_opensource_note,
            bulletItems: _openSource,
          ),
          _section(
            context,
            title: l10n.thanks_feedback_section,
            note: l10n.thanks_feedback_note,
            names: _feedback,
          ),
        ],
      ),
    );
  }

  Widget _section(
    BuildContext context, {
    required String title,
    required String note,
    List<String>? names,
    List<String>? bulletItems,
    bool highlight = false,
  }) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 16.5,
              fontWeight: FontWeight.w800,
              color: highlight
                  ? theme.colorScheme.primary
                  : theme.colorScheme.onSurface,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            note,
            style: TextStyle(
              fontSize: 12.5,
              height: 1.55,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
            ),
          ),
          const SizedBox(height: 10),
          if (names != null) _nameChips(context, names, highlight: highlight),
          if (bulletItems != null)
            ...bulletItems.map(
              (item) => Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 7),
                      child: Text(
                        '·',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w900,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        item,
                        style: TextStyle(
                          fontSize: 13.5,
                          height: 1.5,
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.85,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Nickname label flow layout (rounded background color block, not clickable - only
  /// acknowledgment display).
  Widget _nameChips(BuildContext context, List<String> names,
      {bool highlight = false}) {
    final theme = Theme.of(context);
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: names
          .map(
            (name) => Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: highlight
                    ? theme.colorScheme.primary.withValues(alpha: 0.10)
                    : theme.colorScheme.onSurface.withValues(alpha: 0.06),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                name,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.9),
                ),
              ),
            ),
          )
          .toList(),
    );
  }
}
