import 'package:flutter/material.dart';

import '../../../core/icon_fonts/broken_icons.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../../services/lyric_animation_style.dart';
import '../../../services/preferences_service.dart';
import 'lyric_color_picker_dialog.dart';
import 'lyric_offset_dialog.dart';
import 'lyric_style_dropdown.dart';
import 'lyric_style_sheet.dart';

/// Lyrics settings page: Enter from the three-dot menu on the playback page to centrally manage
/// lyrics-related functions.
///
/// Including desktop lyrics switch, lyrics animation style, lyrics color (not played/currently
/// played/played), overall lyrics offset, online lyrics search, and local imported lyrics.
///
/// The animation style was not on this page before (only the top bar of the full-screen lyrics page
/// can be accessed), but it is part of "How to display lyrics" and can only be found in the
/// settings page; the three entrances share the same drop-down dialog [showLyricStyleSheet], select
/// and write [PreferencesService], and the two places will not be out of sync. The
/// permission/activation logic of the desktop lyrics switch is held by the playback page (requires
/// the player instance to synchronize the progress), so through the [onToggleDesktopLyric] callback
/// delegation, the page is only responsible for displaying the switch status.
class LyricSettingsPage extends StatefulWidget {
  final bool desktopLyricEnabled;
  final Future<void> Function() onToggleDesktopLyric;
  final VoidCallback onSearchOnlineLyrics;
  final VoidCallback onImportLocalLyrics;

  /// The currently playing song (lyrics offset "this song only" scope).
  final String songPath;
  final String songTitle;

  /// Real-time preview of lyrics offset (continuous callback when dragging the slider, only the
  /// memory is changed but not the disk).
  final void Function(int previewMs)? onPreviewLyricOffset;

  const LyricSettingsPage({
    super.key,
    required this.desktopLyricEnabled,
    required this.onToggleDesktopLyric,
    required this.onSearchOnlineLyrics,
    required this.onImportLocalLyrics,
    this.songPath = '',
    this.songTitle = '',
    this.onPreviewLyricOffset,
  });

  @override
  State<LyricSettingsPage> createState() => _LyricSettingsPageState();
}

class _LyricSettingsPageState extends State<LyricSettingsPage> {
  late bool _desktopLyricEnabled;
  late bool _autoDownloadLyrics;

  @override
  void initState() {
    super.initState();
    _desktopLyricEnabled = widget.desktopLyricEnabled;
    _autoDownloadLyrics = PreferencesService.getAutoDownloadLyrics();
  }

  /// The current lyrics animation style (the dialog will automatically download it after selection,
  /// it is only read and not written).
  LyricAnimationStyle get _style => LyricAnimationStyle.fromName(
    PreferencesService.getLyricAnimationStyleName(),
  );

  // ──Three colors of lyrics ────────────────────────────────────────────────────
  // null = not customized (use default color). effective is used for color point/color value display.

  Color? get _unplayed => PreferencesService.getLyricColorUnplayed();
  Color? get _current => PreferencesService.getLyricColorCurrent();
  Color? get _played => PreferencesService.getLyricColorPlayed();

  Future<void> _pickColor({
    required String title,
    required Color effective,
    required Color? custom,
    required Future<void> Function(Color?) save,
  }) async {
    final result = await showLyricColorPicker(
      context,
      currentColor: effective,
      title: title,
    );
    if (result == null || !mounted) return;
    await save(result.reset ? null : result.color);
    if (!mounted) return;
    setState(() {});
  }

  Widget _colorDot(Color color, ThemeData theme) {
    return Container(
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: Border.all(
          color: theme.colorScheme.onSurface.withValues(alpha: 0.25),
          width: 1,
        ),
      ),
    );
  }

  /// Color value copy: Always display the hex of the currently active color (the default color is
  /// also a specific color).
  String _colorLabel(Color effective) {
    final hex = effective.toARGB32().toRadixString(16).toUpperCase();
    return '#${hex.substring(2)}';
  }

  // ──The overall lyrics are shifted ─────────────────────────────────────────────────

  int? get _songOffsetMs =>
      PreferencesService.getLyricOffsetForSong(widget.songPath);

  /// Effective offset: single coverage takes priority, otherwise global.
  int get _effectiveOffsetMs =>
      _songOffsetMs ?? PreferencesService.getLyricOffsetGlobal();

  String _offsetSubtitle() {
    final scope = _songOffsetMs != null
        ? L10n.of(context).lyric_offset_scope_current
        : L10n.of(context).lyric_offset_scope_global;
    return '${formatLyricOffset(_effectiveOffsetMs)} · $scope';
  }

  Future<void> _showOffsetDialog() async {
    await LyricOffsetDialog.show(
      context,
      songPath: widget.songPath,
      songTitle: widget.songTitle,
      globalMs: PreferencesService.getLyricOffsetGlobal(),
      songMs: _songOffsetMs,
      effectiveMs: _effectiveOffsetMs,
      onPreview: widget.onPreviewLyricOffset ?? (_) {},
    );
    if (!mounted) return;
    setState(() {});
  }

  /// Unified entry style: rounded border card. This page does not draw dividing lines, and the item
  /// boundaries are presented by their respective strokes (the stroke color has the same origin as
  /// the global dividerColor 12% onSurface).
  Widget _bordered(Widget child, ThemeData theme) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: theme.colorScheme.onSurface.withValues(alpha: 0.12),
        ),
      ),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final effUnplayed = _unplayed ?? kLyricColorUnplayedDefault;
    final effCurrent = _current ?? kLyricColorCurrentDefault;
    final effPlayed = _played ?? kLyricColorPlayedDefault;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          l10n.lyric_settings,
          style: const TextStyle(fontWeight: FontWeight.w700),
        ),
        centerTitle: true,
      ),
      body: ListView(
        children: [
          const SizedBox(height: 8),
          // ── Desktop lyrics floating window ───────────────────────────────────────────
          _bordered(
            SwitchListTile(
              secondary: const Icon(Broken.note_text),
              title: Text(
                l10n.ui_desktop_lyric,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              value: _desktopLyricEnabled,
              activeThumbColor: theme.colorScheme.primary,
              onChanged: (_) async {
                await widget.onToggleDesktopLyric();
                if (!mounted) return;
                setState(
                  () => _desktopLyricEnabled =
                      PreferencesService.getDesktopLyricEnabled(),
                );
              },
            ),
            theme,
          ),
          // ── Automatically download lyrics ────────────────────────────────────────────
          // Automatically search online when there are no local lyrics (word-by-word priority). Enabled by default.
          _bordered(
            SwitchListTile(
              secondary: const Icon(Icons.download_for_offline_outlined),
              title: Text(
                l10n.ui_auto_download_lyrics,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(l10n.ui_auto_download_lyrics_desc),
              value: _autoDownloadLyrics,
              activeThumbColor: theme.colorScheme.primary,
              onChanged: (v) async {
                await PreferencesService.saveAutoDownloadLyrics(v);
                if (!mounted) return;
                setState(() => _autoDownloadLyrics = v);
              },
            ),
            theme,
          ),
          // ── Lyric animation style ────────────────────────────────────────────
          _bordered(
            ListTile(
              leading: const Icon(Icons.animation_rounded),
              title: Text(
                l10n.lyric_animation_style,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(lyricStyleName(l10n, _style)),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => showLyricStyleDialog(
                context,
                current: _style,
                onSelected: (_) => setState(() {}),
              ),
            ),
            theme,
          ),
          // ──Search lyrics online ────────────────────────────────────────────
          // (The entrance to the lyrics search source has been removed: the source selection is unified at the top of the "Search Lyrics Online" dialog
          // The ChoiceChip line - the two entrances are expensive to maintain, and only need to cut the source when searching.)
          _bordered(
            ListTile(
              leading: const Icon(Icons.search_rounded),
              title: Text(
                l10n.ui_search_lyrics_online,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () {
                Navigator.pop(context);
                widget.onSearchOnlineLyrics();
              },
            ),
            theme,
          ),
          // ── Import lyrics locally ─────────────────────────────────────────────
          _bordered(
            ListTile(
              leading: const Icon(Icons.folder_open_rounded),
              title: Text(
                l10n.ui_select_lyrics_file,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () {
                Navigator.pop(context);
                widget.onImportLocalLyrics();
              },
            ),
            theme,
          ),
          // ──The overall lyrics are shifted ───────────────────────────────────────────
          _bordered(
            ListTile(
              leading: const Icon(Icons.timer_outlined),
              title: Text(l10n.lyric_offset),
              subtitle: Text(_offsetSubtitle()),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: _showOffsetDialog,
            ),
            theme,
          ),
          // ──Lyric color ────────────────────────────────────────────────
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
            child: Row(
              children: [
                const Icon(Icons.palette_outlined, size: 20),
                const SizedBox(width: 16),
                Text(
                  l10n.lyric_color_settings,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.9),
                  ),
                ),
              ],
            ),
          ),
          _bordered(
            ListTile(
              leading: const Icon(Icons.lyrics_outlined),
              title: Text(l10n.lyric_color_unplayed),
              subtitle: Text(l10n.lyric_color_unplayed_desc),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _colorLabel(effUnplayed),
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _colorDot(effUnplayed, theme),
                ],
              ),
              onTap: () => _pickColor(
                title: l10n.lyric_color_unplayed,
                effective: effUnplayed,
                custom: _unplayed,
                save: PreferencesService.saveLyricColorUnplayed,
              ),
            ),
            theme,
          ),
          _bordered(
            ListTile(
              leading: const Icon(Icons.music_note_rounded),
              title: Text(l10n.lyric_color_current),
              subtitle: Text(l10n.lyric_color_current_desc),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _colorLabel(effCurrent),
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _colorDot(effCurrent, theme),
                ],
              ),
              onTap: () => _pickColor(
                title: l10n.lyric_color_current,
                effective: effCurrent,
                custom: _current,
                save: PreferencesService.saveLyricColorCurrent,
              ),
            ),
            theme,
          ),
          _bordered(
            ListTile(
              leading: const Icon(Icons.playlist_add_check_rounded),
              title: Text(l10n.lyric_color_played),
              subtitle: Text(l10n.lyric_color_played_desc),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _colorLabel(effPlayed),
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _colorDot(effPlayed, theme),
                ],
              ),
              onTap: () => _pickColor(
                title: l10n.lyric_color_played,
                effective: effPlayed,
                custom: _played,
                save: PreferencesService.saveLyricColorPlayed,
              ),
            ),
            theme,
          ),
        ],
      ),
    );
  }
}
