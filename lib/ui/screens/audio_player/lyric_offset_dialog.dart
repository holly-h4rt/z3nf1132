import 'package:flutter/material.dart';

import '../../../l10n/generated/app_localizations.dart';
import '../../../services/preferences_service.dart';

/// Lyric offset text (e.g. `+1.2s` / `-0.5s` / `0.0s`).
String formatLyricOffset(int ms) {
  final s = ms / 1000.0;
  final sign = s > 0 ? '+' : '';
  return '$sign${s.toStringAsFixed(1)}s';
}

/// Pop-up window for overall lyrics offset setting (shared by the top bar of the full-screen lyrics
/// page/lyrics settings page).
///
/// - **Scope**: "Current song" only takes effect on the song being played (covering the whole world),
/// "Global" takes effect for all songs; "Current song" is selected by default;
/// - Slider range ±30s, step 0.1s; real-time preview through [onPreview] during dragging
/// (Only change the memory and not delete the disk), click "OK" to write the preferences;
/// - Click the offset value displayed above to pop up the manual input box (unit is second, supports decimals and negative signs);
/// - Returns the new effective offset (milliseconds); canceling will restore the value when entering the dialog.
class LyricOffsetDialog extends StatefulWidget {
  final String songPath;
  final String songTitle;
  final int globalMs;
  final int? songMs; // null = no single coverage
  final int effectiveMs;

  /// Real-time preview callback (continuously triggered when dragging the slider; called back once
  /// with the original value when canceled).
  final void Function(int previewMs) onPreview;

  const LyricOffsetDialog({
    super.key,
    required this.songPath,
    required this.songTitle,
    required this.globalMs,
    required this.songMs,
    required this.effectiveMs,
    required this.onPreview,
  });

  /// Pops up the lyrics offset dialog; returns the new effective offset (milliseconds), returns
  /// null if canceled.
  static Future<int?> show(
    BuildContext context, {
    required String songPath,
    required String songTitle,
    required int globalMs,
    required int? songMs,
    required int effectiveMs,
    required void Function(int previewMs) onPreview,
  }) {
    return showDialog<int>(
      context: context,
      builder: (_) => LyricOffsetDialog(
        songPath: songPath,
        songTitle: songTitle,
        globalMs: globalMs,
        songMs: songMs,
        effectiveMs: effectiveMs,
        onPreview: onPreview,
      ),
    );
  }

  @override
  State<LyricOffsetDialog> createState() => _LyricOffsetDialogState();
}

class _LyricOffsetDialogState extends State<LyricOffsetDialog> {
  /// 0 = current song, 1 = global.
  late int _scope;

  /// Single overlay (local view; null after clearing, deleted when confirmed).
  int? _songOverrideMs;

  /// Have you clicked "Clear Offset of This Song" (not yet confirmed).
  bool _clearSong = false;

  late double _valueSec;

  int get _minMs => PreferencesService.lyricOffsetMinMs;
  int get _maxMs => PreferencesService.lyricOffsetMaxMs;

  @override
  void initState() {
    super.initState();
    _songOverrideMs = widget.songMs;
    // Default edit "Current Song": Offset in most scenes is individually calibrated for a certain song.
    // "Global" is reserved as an advanced option and can be switched manually when needed.
    _scope = 0;
    _valueSec = (_songOverrideMs ?? widget.globalMs) / 1000.0;
  }

  /// Under the current scope + slider value, the offset will take effect after confirmation.
  int _effectiveFor(int scope, double valueSec) {
    final v = (valueSec * 1000).round().clamp(_minMs, _maxMs);
    if (scope == 0) return v; // Edit this song coverage → immediately become the effective value
    return _songOverrideMs ?? v; // Edit global → If there is coverage, coverage will still win
  }

  void _onScopeChanged(int scope) {
    if (scope == _scope) return;
    setState(() {
      _scope = scope;
      // When switching scopes, align the slider to the current value of the scope.
      _valueSec =
          (scope == 0
              ? (_songOverrideMs ?? widget.globalMs)
              : widget.globalMs) /
          1000.0;
    });
    widget.onPreview(_effectiveFor(_scope, _valueSec));
  }

  void _onSlider(double v) {
    setState(() {
      _valueSec = v;
      _clearSong = false; // Clear and then drag → Save as new override value
    });
    widget.onPreview(_effectiveFor(_scope, v));
  }

  /// Click on the offset value → a manual input box pops up (unit: seconds, supports decimals and
  /// negative signs).
  ///
  /// The input only changes the memory and is linked to the slider (via the same preview link via
  /// [_onSlider]), and is still uniformly placed by the outer "OK"; the input that cannot be parsed
  /// is closed by "Don't modify".
  Future<void> _showManualInput() async {
    final l10n = L10n.of(context);
    final controller = TextEditingController(
      text: _valueSec.toStringAsFixed(1),
    );
    final input = await showDialog<double>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Theme.of(ctx).scaffoldBackgroundColor,
        title: Text(
          l10n.lyric_offset_input_title,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
        ),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(
            decimal: true,
            signed: true,
          ),
          textInputAction: TextInputAction.done,
          decoration: InputDecoration(
            labelText: l10n.lyric_offset_input_hint,
            suffixText: 's',
          ),
          onSubmitted: (s) => Navigator.pop(ctx, _parseOffsetSec(s)),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(MaterialLocalizations.of(ctx).cancelButtonLabel),
          ),
          TextButton(
            onPressed: () =>
                Navigator.pop(ctx, _parseOffsetSec(controller.text)),
            child: Text(MaterialLocalizations.of(ctx).okButtonLabel),
          ),
        ],
      ),
    );
    controller.dispose();
    if (input == null || !mounted) return;
    final clamped = input.clamp(_minMs / 1000.0, _maxMs / 1000.0);
    // Keep the same 0.1s step as the slider.
    _onSlider((clamped * 10).round() / 10);
  }

  /// Parse manual input (seconds): compatible with `1.2` / `+1.2` / `-0.5` / `1.2s` / `1.2 seconds`;
  /// returns null if it cannot be parsed (the caller will treat it as "no modification").
  double? _parseOffsetSec(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return null;
    s = s.replaceAll(RegExp(r'[sS\u79d2]+$'), '').trim();
    if (s.startsWith('+')) s = s.substring(1);
    if (s.isEmpty) return null;
    return double.tryParse(s);
  }

  void _reset() {
    setState(() => _valueSec = 0);
    widget.onPreview(_effectiveFor(_scope, 0));
  }

  /// Clear this song overlay: the slider returns to the global value, and the single preference is
  /// deleted when confirmed.
  void _clearSongOffset() {
    setState(() {
      _clearSong = true;
      _songOverrideMs = null;
      _valueSec = widget.globalMs / 1000.0;
    });
    widget.onPreview(_effectiveFor(_scope, _valueSec));
  }

  Future<void> _confirm() async {
    final v = (_valueSec * 1000).round().clamp(_minMs, _maxMs);
    if (_scope == 0) {
      if (_clearSong) {
        await PreferencesService.removeLyricOffsetForSong(widget.songPath);
      } else {
        await PreferencesService.saveLyricOffsetForSong(widget.songPath, v);
      }
    } else {
      await PreferencesService.saveLyricOffsetGlobal(v);
    }
    if (!mounted) return;
    Navigator.pop(context, _effectiveFor(_scope, _valueSec));
  }

  void _cancel() {
    // Restore the effective value when entering the dialog.
    widget.onPreview(widget.effectiveMs);
    Navigator.pop(context, null);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final primary = theme.colorScheme.primary;
    final effective = _effectiveFor(_scope, _valueSec);
    final overridden = _scope == 1 && _songOverrideMs != null;

    return AlertDialog(
      backgroundColor: theme.scaffoldBackgroundColor,
      title: Text(
        l10n.lyric_offset,
        style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Current song name (object of scope "current song")
            Text(
              widget.songTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
              ),
            ),
            const SizedBox(height: 12),
            // Scope switching
            SegmentedButton<int>(
              segments: [
                ButtonSegment(
                  value: 0,
                  icon: const Icon(Icons.music_note_rounded, size: 16),
                  label: Text(l10n.lyric_offset_scope_current),
                ),
                ButtonSegment(
                  value: 1,
                  icon: const Icon(Icons.public_rounded, size: 16),
                  label: Text(l10n.lyric_offset_scope_global),
                ),
              ],
              selected: {_scope},
              onSelectionChanged: (s) => _onScopeChanged(s.first),
            ),
            const SizedBox(height: 8),
            // Offset value (click to enter manually) + slider
            Center(
              child: Tooltip(
                message: l10n.lyric_offset_input_title,
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: _showManualInput,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 6,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          formatLyricOffset((_valueSec * 1000).round()),
                          style: TextStyle(
                            fontSize: 26,
                            fontWeight: FontWeight.w800,
                            color: primary,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(width: 6),
                        Icon(
                          Icons.edit_outlined,
                          size: 14,
                          color: primary.withValues(alpha: 0.55),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Slider(
              value: _valueSec.clamp(_minMs / 1000.0, _maxMs / 1000.0),
              min: _minMs / 1000.0,
              max: _maxMs / 1000.0,
              divisions: (_maxMs - _minMs) ~/ 100,
              label: formatLyricOffset((_valueSec * 1000).round()),
              onChanged: _onSlider,
            ),
            // Effective value description
            Text(
              '${l10n.lyric_offset_effective}: '
              '${formatLyricOffset(effective)}'
              '${overridden ? '（${l10n.lyric_offset_scope_current}）' : ''}',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              l10n.lyric_offset_desc,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 11,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: _reset, child: Text(l10n.lyric_offset_reset)),
        if (_scope == 0 && _songOverrideMs != null)
          TextButton(
            onPressed: _clearSongOffset,
            child: Text(l10n.lyric_offset_clear_current),
          ),
        TextButton(
          onPressed: _cancel,
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        FilledButton(
          onPressed: _confirm,
          child: Text(MaterialLocalizations.of(context).okButtonLabel),
        ),
      ],
    );
  }
}
