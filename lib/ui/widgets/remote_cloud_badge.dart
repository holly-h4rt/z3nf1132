import 'package:flutter/material.dart';
import '../../core/icon_fonts/broken_icons.dart';

/// Cloud badge in the top-left corner of remote file/folder thumbnails, visually matching the remote media cloud badge on category pages,
/// helping users tell local files apart from remote (SMB/FTP/SFTP/WebDAV, etc.) files.
///
/// This widget returns a [Positioned] and must be used inside the thumbnail container's [Stack].
class RemoteCloudBadge extends StatelessWidget {
  final double size;
  final double top;
  final double left;

  const RemoteCloudBadge({
    super.key,
    this.size = 12,
    this.top = 4,
    this.left = 4,
  });

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: top,
      left: left,
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.5),
          shape: BoxShape.circle,
        ),
        child: Icon(Broken.cloud, color: Colors.white, size: size),
      ),
    );
  }
}
