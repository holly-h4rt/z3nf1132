import 'package:flutter/material.dart';
import '../../core/icon_fonts/broken_icons.dart';

/// Archive format icon: reuses the bundle icon (Broken.box) on top with the format label (ZIP, 7Z, RAR, etc.) below.
class ArchiveTypeIcon extends StatelessWidget {
  final String label;
  final Color color;
  final double iconScale;

  const ArchiveTypeIcon({
    super.key,
    required this.label,
    required this.color,
    this.iconScale = 1.0,
  });

  @override
  Widget build(BuildContext context) {
    final scale = iconScale;
    final baseSize = 28 * scale;
    final iconSize = baseSize * 0.72;
    final fontSize = _labelFontSize(label) * scale;

    return SizedBox(
      width: baseSize,
      height: baseSize,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Broken.box,
            size: iconSize,
            color: color,
          ),
          SizedBox(height: 1 * scale),
          Text(
            label,
            style: TextStyle(
              fontSize: fontSize,
              fontWeight: FontWeight.w800,
              color: color,
              letterSpacing: 0.3,
              height: 1.0,
            ),
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.clip,
          ),
        ],
      ),
    );
  }

  /// Adapt the font size to the label length.
  double _labelFontSize(String label) {
    switch (label.length) {
      case 1:
      case 2:
        return 8.5;
      case 3:
        return 7.5;
      case 4:
        return 6.5;
      default:
        return 5.5;
    }
  }
}
