import 'package:auto_size_text/auto_size_text.dart';
import 'package:flutter/material.dart';

/// Shared button for the multi-select action bar: icon plus optional text label.
///
/// Extracted so [SelectionActionBar] (browse and recent pages) and
/// [MediaCategoryScreen] (image, video, audio, document, and other category pages)
/// share one implementation of the hide-label behavior
/// (`FileManagerProvider.hideActionText`) so look and behavior stay consistent.
class ActionBarButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color? color;
  final bool hideLabel;

  const ActionBarButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.color,
    this.hideLabel = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final displayColor = color ?? theme.colorScheme.primary;

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: displayColor, size: 24),
            if (!hideLabel) ...[
              const SizedBox(height: 4),
              AutoSizeText(
                label,
                minFontSize: 8,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  color: displayColor,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
