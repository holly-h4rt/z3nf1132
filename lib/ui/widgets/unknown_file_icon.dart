import 'package:flutter/material.dart';

/// Unknown-format file icon: grey file icon + question mark in the center.
/// Used as the fallback display for files whose format cannot be recognized.
class UnknownFileIcon extends StatelessWidget {
  final double size;
  const UnknownFileIcon({super.key, this.size = 28});

  @override
  Widget build(BuildContext context) {
    final questionSize = size * 0.46;
    return Stack(
      alignment: Alignment.center,
      children: [
        Icon(Icons.insert_drive_file_outlined, color: Colors.grey.shade400, size: size),
        Icon(Icons.question_mark, color: Colors.grey.shade600, size: questionSize),
      ],
    );
  }
}
