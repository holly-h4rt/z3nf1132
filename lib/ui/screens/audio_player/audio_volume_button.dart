import 'package:flutter/material.dart';

import '../../../core/icon_fonts/broken_icons.dart';
import '../../../services/system_volume_service.dart';

/// Volume button (far right of the audio player's bottom toolbar).
///
/// Interaction (two-way sync with the system media volume STREAM_MUSIC):
/// * **Tap** = mute / restore the volume from before muting (remembered in [SystemVolumeService]);
/// * **Press and drag horizontally** = continuous adjustment (either direction; about 180px covers the full range);
/// * Changes from the volume keys / system volume panel are reflected on the icon in real time via volume_events
///   (muted / low / high), without relying on fake state maintained by the button itself.
class AudioVolumeButton extends StatefulWidget {
  final double iconSize;
  final BoxConstraints constraints;
  final Color accentColor;

  const AudioVolumeButton({
    super.key,
    required this.iconSize,
    required this.constraints,
    required this.accentColor,
  });

  @override
  State<AudioVolumeButton> createState() => _AudioVolumeButtonState();
}

class _AudioVolumeButtonState extends State<AudioVolumeButton> {
  final SystemVolumeService _svc = SystemVolumeService.instance;
  double? _dragStartVolume;

  @override
  void initState() {
    super.initState();
    // Idempotent: read the current system volume and subscribe to volume-change broadcasts (takes effect on first entry).
    _svc.ensureInitialized();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ValueListenableBuilder<double>(
      valueListenable: _svc.volume,
      builder: (context, vol, _) {
        final muted = vol <= 0.001;
        final icon = muted
            ? Broken.volume_cross
            : (vol < 0.4 ? Broken.volume_low : Broken.volume_up);
        final color = muted
            ? theme.colorScheme.onSurface.withValues(alpha: 0.55)
            : theme.colorScheme.onSurface.withValues(alpha: 0.8);
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _svc.toggleMute(),
          onHorizontalDragStart: (_) => _dragStartVolume = vol,
          onHorizontalDragUpdate: (d) {
            final start = _dragStartVolume ?? vol;
            // 180 logical pixels = full range; draggable in either direction.
            _svc.setVolume(start + d.delta.dx / 180);
          },
          onHorizontalDragEnd: (_) => _dragStartVolume = null,
          onHorizontalDragCancel: () => _dragStartVolume = null,
          child: Container(
            width: widget.constraints.minWidth,
            height: widget.constraints.minHeight,
            alignment: Alignment.center,
            child: Icon(icon, size: widget.iconSize, color: color),
          ),
        );
      },
    );
  }
}
