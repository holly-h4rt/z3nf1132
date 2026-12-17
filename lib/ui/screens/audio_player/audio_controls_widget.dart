import 'dart:io';
import 'package:flutter/material.dart';
import '../../../core/icon_fonts/broken_icons.dart';
import 'package:z3nf113/core/utils.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'audio_volume_button.dart';

class AudioControlsWidget extends StatelessWidget {
  final bool isPlaying;
  final VoidCallback onPlayPause;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
  final VoidCallback onShowLyrics;
  final VoidCallback onShowSleepTimer;
  final VoidCallback onShowEqualizer;
  final VoidCallback onShowQueue;
  // 0=sequential, 1=list loop, 2=single loop, 3=shuffle
  final int playbackMode;

  /// Select the playback mode from the dialog menu (value is the same as the encoding of
  /// [playbackMode]).
  final ValueChanged<int> onPlaybackModeSelected;
  final Color accentColor;
  // 0=off, 1=single line, 2=multi line, 3=full panel
  final int lyricsDisplayMode;
  // The path of the currently playing file, used to infer the actual format and bit depth from the extension/file header
  final String? audioPath;

  /// Compact mode (horizontal screen and other short viewports): Play button 76→56, line spacing
  /// 32→10, tool key 40→32, ensuring that the "main control row + bottom tool row" is fully visible
  /// within the height of the horizontal screen.
  final bool compact;

  const AudioControlsWidget({
    super.key,
    required this.isPlaying,
    required this.onPlayPause,
    required this.onPrevious,
    required this.onNext,
    required this.onShowLyrics,
    required this.onShowSleepTimer,
    required this.onShowEqualizer,
    required this.onShowQueue,
    required this.playbackMode,
    required this.onPlaybackModeSelected,
    required this.accentColor,
    this.lyricsDisplayMode = 0,
    this.audioPath,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final compact = this.compact;
    // Geometric parameters of compact mode (normal mode is consistent with original values).
    final mainIconSize = compact ? 26.0 : 32.0;
    final playSize = compact ? 56.0 : 76.0;
    final playIconSize = compact ? 30.0 : 38.0;
    final rowGap = compact ? 10.0 : 16.0;
    final sectionGap = compact ? 10.0 : 32.0;
    final utilIconSize = compact ? 20.0 : 22.0;
    final utilConstraints = BoxConstraints(
      minWidth: compact ? 32 : 40,
      minHeight: compact ? 32 : 40,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // Main Playback Row (the current/total duration has been moved below the wave component progress bar, only the control keys remain here)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              // Main Control Buttons
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Previous Track
                  IconButton(
                    icon: const Icon(Broken.previous),
                    iconSize: mainIconSize,
                    color: onPrevious != null
                        ? theme.colorScheme.onSurface
                        : theme.colorScheme.onSurface.withValues(alpha: 0.25),
                    onPressed: onPrevious,
                  ),
                  SizedBox(width: rowGap),
                  // Big Play / Pause Circle (Indigo / Accent Tint matching Screenshot 2)
                  GestureDetector(
                    onTap: onPlayPause,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 250),
                      width: playSize,
                      height: playSize,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: Color.alphaBlend(accentColor.withValues(alpha: 0.75), theme.colorScheme.surface),
                        boxShadow: [
                          BoxShadow(
                            color: accentColor.withValues(alpha: isPlaying ? 0.4 : 0.15),
                            blurRadius: isPlaying ? 28 : 12,
                            spreadRadius: isPlaying ? 6 : 2,
                            offset: const Offset(0, 8),
                          ),
                        ],
                      ),
                      child: Center(
                        child: AnimatedSwitcher(
                          duration: const Duration(milliseconds: 200),
                          transitionBuilder: (child, animation) => ScaleTransition(
                            scale: animation,
                            child: child,
                          ),
                          child: Icon(
                            isPlaying ? Broken.pause : Broken.play,
                            key: ValueKey(isPlaying),
                            color: Colors.white,
                            size: playIconSize,
                          ),
                        ),
                      ),
                    ),
                  ),
                  SizedBox(width: rowGap),
                  // Next Track
                  IconButton(
                    icon: const Icon(Broken.next),
                    iconSize: mainIconSize,
                    color: onNext != null
                        ? theme.colorScheme.onSurface
                        : theme.colorScheme.onSurface.withValues(alpha: 0.25),
                    onPressed: onNext,
                  ),
                ],
              ),
            ],
          ),
        ),
        SizedBox(height: sectionGap),
        // Bottom Utility Row - The sound quality logo has been moved to the right edge of the title row (2026-10-30);
        // On the far right of the tool row are the volume buttons. The six buttons **evenly cover the entire row** (spaceEvenly,
        // 2026-10-30: It was originally crowded in the middle, with large areas of white space on the left and right).
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
                    // Playback mode: Click up to pop up the menu selection mode (do not click again
                    // switch one). When the PopupMenuButton is at the bottom of the screen, the frame will automatically
                    // The menu pops up above the button; the four titles reuse the existing l10n key and are naturally multi-lingual.
                    PopupMenuButton<int>(
                      icon: Icon(
                        playbackMode == 0
                            ? Icons.playlist_play_rounded
                            : playbackMode == 1
                                ? Icons.repeat_rounded
                                : playbackMode == 2
                                    ? Icons.repeat_one_rounded
                                    : Icons.shuffle_rounded,
                      ),
                      iconSize: utilIconSize,
                      constraints: utilConstraints,
                      padding: EdgeInsets.zero,
                      tooltip: playbackMode == 0
                          ? L10n.of(context).ui_play_mode_sequential
                          : playbackMode == 1
                              ? L10n.of(context).ui_play_mode_list_loop
                              : playbackMode == 2
                                  ? L10n.of(context).ui_play_mode_single_loop
                                  : L10n.of(context).ui_play_mode_shuffle,
                      color: theme.brightness == Brightness.dark
                          ? const Color(0xFF2A2A3C)
                          : null,
                      initialValue: playbackMode,
                      onSelected: onPlaybackModeSelected,
                      itemBuilder: (ctx) => [
                        _playModeItem(ctx, 0, Icons.playlist_play_rounded,
                            L10n.of(context).ui_play_mode_sequential),
                        _playModeItem(ctx, 1, Icons.repeat_rounded,
                            L10n.of(context).ui_play_mode_list_loop),
                        _playModeItem(ctx, 2, Icons.repeat_one_rounded,
                            L10n.of(context).ui_play_mode_single_loop),
                        _playModeItem(ctx, 3, Icons.shuffle_rounded,
                            L10n.of(context).ui_play_mode_shuffle),
                      ],
                    ),
                    // Sound FX / Equalizer
                    IconButton(
                      icon: const Icon(Icons.tune_rounded),
                      iconSize: utilIconSize,
                      constraints: utilConstraints,
                      padding: EdgeInsets.zero,
                      tooltip: L10n.of(context).ui_sound_effects,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                      onPressed: onShowEqualizer,
                    ),
                    // Lyrics display mode toggle
                    IconButton(
                      icon: const Icon(Broken.document),
                      iconSize: utilIconSize,
                      constraints: utilConstraints,
                      padding: EdgeInsets.zero,
                      tooltip: lyricsDisplayMode == 0
                          ? L10n.of(context).ui_lyrics_mode_off
                          : lyricsDisplayMode == 1
                              ? L10n.of(context).ui_lyrics_mode_single_line
                              : lyricsDisplayMode == 2
                                  ? L10n.of(context).ui_lyrics_mode_multi_line
                                  : L10n.of(context).ui_lyrics_mode_full_panel,
                      // Only highlighted when lyrics are actually displayed (mode is not off);
                      // The closed state unifies the neutral color to avoid the misleading of always-on light caused by "lyrics".
                      color: lyricsDisplayMode != 0
                          ? accentColor
                          : theme.colorScheme.onSurface.withValues(alpha: 0.8),
                      onPressed: onShowLyrics,
                    ),
                    // Sleep Timer
                    IconButton(
                      icon: const Icon(Broken.timer),
                      iconSize: utilIconSize,
                      constraints: utilConstraints,
                      padding: EdgeInsets.zero,
                      tooltip: L10n.of(context).msg47cab5ae,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                      onPressed: onShowSleepTimer,
                    ),
                    // Queue
                    IconButton(
                      icon: const Icon(Icons.queue_music_rounded),
                      iconSize: utilIconSize,
                      constraints: utilConstraints,
                      padding: EdgeInsets.zero,
                      tooltip: L10n.of(context).ui_playback_queue,
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                      onPressed: onShowQueue,
                    ),
                    // Volume: Click to mute/resume; press and hold to drag horizontally to adjust; synchronize with system media volume
                    AudioVolumeButton(
                      iconSize: utilIconSize,
                      constraints: utilConstraints,
                      accentColor: accentColor,
                    ),
            ],
          ),
        ),
      ],
    );
  }

  /// Play mode menu item: icon + localized title, current mode has a check mark.
  PopupMenuItem<int> _playModeItem(
    BuildContext context,
    int value,
    IconData icon,
    String label,
  ) {
    final theme = Theme.of(context);
    final selected = playbackMode == value;
    return PopupMenuItem<int>(
      value: value,
      child: Row(
        children: [
          Icon(
            icon,
            size: 18,
            color: selected
                ? theme.colorScheme.primary
                : theme.colorScheme.onSurface.withValues(alpha: 0.75),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                color: selected ? theme.colorScheme.primary : null,
              ),
            ),
          ),
          if (selected)
            Icon(Icons.check_rounded,
                size: 18, color: theme.colorScheme.primary),
        ],
      ),
    );
  }
}

/// Sound quality logo (capsule style): format + bit depth.
///
/// 2026-10-30 Moved from the left side of the tool row at the bottom to the left side of "Collect
/// Hearts" on the playback page (the same for vertical and horizontal screens), and placed
/// [AudioQualityBadge] directly from the playback page; the space vacated by the tool row was given
/// to the volume button.
class AudioQualityBadge extends StatelessWidget {
  final String? audioPath;
  final Color accentColor;

  const AudioQualityBadge({
    super.key,
    this.audioPath,
    required this.accentColor,
  });

  @override
  Widget build(BuildContext context) {
    // 2026-10-30: Remove the background color and border - the previous rounded capsule stroke looked too much like a clickable button;
    // Now only the accent color text of "Icon + Format Text" is retained (the logo is not interactive).
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.high_quality_rounded, color: accentColor, size: 16),
        const SizedBox(width: 6),
        _QualityLabel(audioPath: audioPath, accentColor: accentColor),
      ],
    );
  }
}

/// Sound quality tag ontology: Infer the real format (extension) and bit depth (FLAC/WAV file
/// header) based on the file path. When the bit depth cannot be determined, only the format will be
/// displayed, and the false bit depth will never be displayed (fixing the previous hard-coded "FLAC
/// • 24-bit").
class _QualityLabel extends StatefulWidget {
  final String? audioPath;
  final Color accentColor;
  const _QualityLabel({this.audioPath, required this.accentColor});

  @override
  State<_QualityLabel> createState() => _QualityLabelState();
}

class _QualityLabelState extends State<_QualityLabel> {
  String _label = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _QualityLabel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.audioPath != widget.audioPath) {
      setState(() => _label = '');
      _load();
    }
  }

  void _load() {
    final path = widget.audioPath;
    final format =
        (path == null || path.isEmpty) ? '' : FileUtils.getAudioTypeLabel(path);
    if (mounted) setState(() => _label = format);
    // Only local real file paths attempt to read the file header to infer the bit depth (excluding content://, http(s)://, cryptremote://, etc.)
    if (path == null || path.isEmpty || path.contains('://')) return;
    _loadBits(format, path);
  }

  Future<void> _loadBits(String format, String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return;
      final chunk = await file.openRead(0, 65536).first;
      final bits = _detectBitsPerSample(chunk, format);
      if (bits != null && mounted) setState(() => _label = '$format • $bits-bit');
    } catch (_) {
      // Conservatively retain only format tags on read failure (permissions/encryption/corruption)
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_label.isEmpty) {
      return const SizedBox(width: 8, height: 14);
    }
    return Text(
      _label,
      style: TextStyle(
        color: widget.accentColor,
        fontSize: 12,
        fontWeight: FontWeight.bold,
        letterSpacing: 0.3,
      ),
    );
  }
}

/// Infer bit depth from first 64KB of file header (reliable only for FLAC / WAV).
int? _detectBitsPerSample(List<int> b, String format) {
  if (b.length < 12) return null;
  // FLAC: 'fLaC' magic number; bits-per-sample in STREAMINFO is located at file offset 20~21 bytes
  if (format == 'FLAC' &&
      b[0] == 0x66 &&
      b[1] == 0x4C &&
      b[2] == 0x41 &&
      b[3] == 0x43) {
    if (b.length < 22) return null;
    final bits = (((b[20] >> 7) & 1) << 4) | (b[21] & 0x0F);
    if (bits >= 4 && bits <= 32) return bits;
    return null;
  }
  // WAV: 'RIFF'...'WAVE', scan the fmt block to get bitsPerSample
  if (format == 'WAV' &&
      b[0] == 0x52 &&
      b[1] == 0x49 &&
      b[2] == 0x46 &&
      b[3] == 0x46 &&
      b[8] == 0x57 &&
      b[9] == 0x41 &&
      b[10] == 0x56 &&
      b[11] == 0x45) {
    var i = 12;
    while (i + 8 <= b.length) {
      final id = String.fromCharCodes(b.sublist(i, i + 4));
      final size = _le32(b, i + 4);
      if (id == 'fmt ') {
        if (i + 8 + 16 <= b.length) {
          final bits = _le16(b, i + 8 + 14);
          if (bits >= 4 && bits <= 32) return bits;
        }
        return null;
      }
      i += 8 + size + (size & 1);
    }
    return null;
  }
  return null;
}

int _le16(List<int> b, int off) => b[off] | (b[off + 1] << 8);
int _le32(List<int> b, int off) =>
    b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24);


