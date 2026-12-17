import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

import '../../core/icon_fonts/broken_icons.dart';

/// "Version Update" full-screen page.
///
/// Changelogs are hard-coded; the latest version is expanded and older versions are collapsed.
class UpdateScreen extends StatefulWidget {
  const UpdateScreen({super.key});

  @override
  State<UpdateScreen> createState() => _UpdateScreenState();
}

class _UpdateScreenState extends State<UpdateScreen> {
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.ui_view_update),
        centerTitle: true,
      ),
      body: ListView(
        physics: const BouncingScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              l10n.msg305734ce,
              style: theme.textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.bold),
            ),
          ),
          const SizedBox(height: 8),
          _buildChangelogList(theme, l10n),
        ],
      ),
    );
  }

  // Changelogs are hard-coded (not l10n). The current version is expanded; older versions are collapsed.
  //
  // To add a release, prepend a new [_Changelog] to [_changelogs] and update [_latestChangelogVersion].

  /// The version number of the current version (the always-expanded, non-collapsible card).
  static const String _latestChangelogVersion = 'v0.0.7';

  /// Update logs for all versions, **latest first**.
  static const List<_Changelog> _changelogs = <_Changelog>[
    _v007,
    _v016,
    _v015,
    _v014,
  ];

  /// ──Current version: v0.0.7 ─────────────────────────────────────────────
  static const _Changelog _v007 = _Changelog(
    version: 'v0.0.7',
    date: '2026-12-17',
    en: [
      _ChangeSection('✨ Changes', [
        'Localized the app interface, comments, and logs into English',
        'Changed the app version to 0.0.7',
      ]),
    ],
  );

  /// ── Previous version: v0.1.6 ─────────────────────────────────────────────
  static const _Changelog _v016 = _Changelog(
    version: 'v0.1.6',
    date: '2026-12-10',
    en: [
      _ChangeSection('✨ Changes', [
        'Removed the audio spectrum visualization from the player',
      ]),
    ],
  );

  /// ── Previous version: v0.1.5 ─────────────────────────────────────────────
  static const _Changelog _v015 = _Changelog(
    version: 'v0.1.5',
    date: '2026-12-10',
    en: [
      _ChangeSection('✨ Changes', [
        'Removed the obsolete aggregated netdisk feature (Quark / Aliyun Drive)',
        'Removed the unused microphone permission',
        'Upgraded the Android plugins and moved to AGP 9 built-in Kotlin',
        'Updated the file picker integration to the latest API',
      ]),
    ],
  );

  /// ── Previous version: v0.1.4 ────────────────────────────────────────────
  static const _Changelog _v014 = _Changelog(
    version: 'v0.1.4',
    date: '2026-12-08',
    en: [
      _ChangeSection('✨ Changes', [
        'Renamed the app to Z3nF113 with a new application ID (com.n1g31.z3nf113)',
        'Removed the online update check and APK download links',
        'Removed the social, contact, donation and share links from the About page',
        'Removed the Sound Meter tool from the toolbox, side drawer and feature search',
        'Removed the upstream changelog history; release notes now start at v0.1.4',
      ]),
    ],
  );

  /// Folded state: The old version card is folded by default, and the key is the version number
  /// (such as `v0.1.4`).
  final Set<String> _expandedOldChangelogs = <String>{};

  void _toggleOldChangelog(String version) {
    setState(() {
      if (!_expandedOldChangelogs.remove(version)) {
        _expandedOldChangelogs.add(version);
      }
    });
  }

  /// Copy one version's changelog as plain text.
  ///
  /// It has the same origin as the screen display (both are generated from [_Changelog]) ⇒ The
  /// pasted content will not deviate from the interface; without any interface copy, the pasted
  /// content will be clean release notes.
  Future<void> _copyChangelogText(L10n l10n, _Changelog data) async {
    final buffer = StringBuffer()
      ..writeln('Z3nF113 ${data.version} (${data.date})')
      ..writeln();
    void writeSections(List<_ChangeSection> sections) {
      for (var k = 0; k < sections.length; k++) {
        if (k > 0) buffer.writeln();
        buffer.writeln(sections[k].title);
        for (final it in sections[k].items) {
          buffer.writeln('\u00b7 $it');
        }
      }
    }

    writeSections(data.en);

    final messenger = ScaffoldMessenger.of(context);
    await Clipboard.setData(ClipboardData(text: buffer.toString().trimRight()));
    if (!mounted) return;
    messenger.showSnackBar(
      SnackBar(
        content: Text(l10n.msg4fb42e6e), // "Copied to clipboard"
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  /// Changelog list of all versions: the latest version is expanded, the others are collapsed.
  Widget _buildChangelogList(ThemeData theme, L10n l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final c in _changelogs)
          _buildChangelogCard(
            theme: theme,
            l10n: l10n,
            data: c,
            collapsible: c.version != _latestChangelogVersion,
          ),
      ],
    );
  }

  /// A changelog card.
  ///
  /// [collapsible] is true = old version (collapsed by default, click the title row to expand);
  /// false = current version (always expanded, no folding entry is given).
  Widget _buildChangelogCard({
    required ThemeData theme,
    required L10n l10n,
    required _Changelog data,
    required bool collapsible,
  }) {
    final expanded =
        !collapsible || _expandedOldChangelogs.contains(data.version);
    final textStyle = TextStyle(
      fontSize: 13.5,
      height: 1.6,
      color: theme.colorScheme.onSurface.withValues(alpha: 0.85),
    );
    final dividerColor = theme.colorScheme.onSurface.withValues(alpha: 0.15);

    Widget item(String text) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text('\u00b7 $text', style: textStyle),
        );
    Widget section(String title) => Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 4),
          child: Text(
            title,
            style: TextStyle(
              fontSize: 14,
              height: 1.6,
              color: theme.colorScheme.primary,
              fontWeight: FontWeight.w700,
            ),
          ),
        );
    Widget divider() => Padding(
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: Container(height: 1, color: dividerColor),
        );
    /// All partitions of a language (insert dividing lines between intervals).
    List<Widget> sectionsOf(List<_ChangeSection> sections) {
      final out = <Widget>[];
      for (var k = 0; k < sections.length; k++) {
        if (k > 0) out.add(divider());
        out.add(section(sections[k].title));
        for (final t in sections[k].items) {
          out.add(item(t));
        }
      }
      return out;
    }

    final copyButton = IconButton(
      onPressed: () => _copyChangelogText(l10n, data),
      tooltip: l10n.ui_copy,
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.all(4),
      constraints: const BoxConstraints(),
      icon: Icon(Broken.copy, size: 16, color: theme.colorScheme.primary),
    );

    final title = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Text(
            data.version,
            style: TextStyle(
              color: theme.colorScheme.primary,
              fontSize: 13,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Text(
          data.date,
          style: TextStyle(
            fontSize: 12,
            color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
          ),
        ),
      ],
    );

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceVariant.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: theme.colorScheme.onSurface.withValues(alpha: 0.06),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!collapsible)
            Row(
              children: [title, const Spacer(), copyButton],
            )
          else
            Row(
              children: [
                Expanded(
                  child: InkWell(
                    onTap: () => _toggleOldChangelog(data.version),
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        children: [
                          title,
                          const Spacer(),
                          Icon(
                            expanded
                                ? Icons.expand_less
                                : Icons.expand_more,
                            size: 20,
                            color: theme.colorScheme.onSurface
                                .withValues(alpha: 0.55),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                copyButton,
              ],
            ),
          if (expanded) ...[
            const SizedBox(height: 14),
            ...sectionsOf(data.en),
          ],
        ],
      ),
    );
  }
}

/// A section (title + entries) in the changelog.
class _ChangeSection {
  const _ChangeSection(this.title, this.items);

  final String title;
  final List<String> items;
}

/// One version's changelog (hard-coded, not l10n).
///
/// Both the interface and the plain text of the "Copy Button" are generated from here** ⇒ The two
/// places are always the same.
class _Changelog {
  const _Changelog({
    required this.version,
    required this.date,
    required this.en,
  });

  /// The shape is `v3.3.0`. Also serves as a key for collapsing the state table.
  final String version;

  /// The shape is `2026-09-28`.
  final String date;

  final List<_ChangeSection> en;
}
