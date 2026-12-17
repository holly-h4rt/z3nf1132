import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../models/network_connection_model.dart';
import '../../services/heif_image_provider.dart';
import 'package:flutter_avif/flutter_avif.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import '../../models/file_item_model.dart';
import '../../core/utils.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../services/pin_service.dart';
import '../../services/app_manager_service.dart';
import '../../services/preferences_service.dart';
import '../../services/media_thumbnail_service.dart';
import '../../providers/media_provider.dart';
import '../../providers/file_manager_provider.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:photo_manager/photo_manager.dart';
import 'file_action_dialogs.dart';
import 'archive_type_icon.dart';
import 'file_type_icon.dart';
import 'unknown_file_icon.dart';
import 'remote_cloud_badge.dart';
import 'install_status_badge.dart';
import 'liquid_pressable.dart';

class FileGridItem extends StatelessWidget {
  final FileItemModel file;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onIconTap;
  final Function(String) onAction;
  final bool isSelected;
  final double iconScale;
  final double itemPaddingMultiplier;
  // Whether to render the "More Actions" button in the upper right corner. File Picker (InternalFilePickerScreen)
  // Pass false when reusing this component - the selector will not be renamed/deleted/set as homepage.
  final bool showActionMenu;
  final NetworkConnectionModel? connection;

  const FileGridItem({
    super.key,
    required this.file,
    required this.onTap,
    this.onLongPress,
    this.onIconTap,
    required this.onAction,
    this.isSelected = false,
    this.iconScale = 1.0,
    this.itemPaddingMultiplier = 1.0,
    this.showActionMenu = true,
    this.connection,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final displayPath = file.displayPath;
    final iconColor = FileUtils.getColorForFile(displayPath, context);
    // showActionMenu=false (the file selector reuses this component) and user settings
    // hideActionMenuButtons Equivalent: Do not render the "more" button and display the information area on the right instead.
    final hideActionMenu = !showActionMenu ||
        context.select<FileManagerProvider, bool>(
          (p) => p.hideActionMenuButtons,
        );

    final isArchive = FileUtils.isArchive(displayPath);
    final isHighlighted = context.select<FileManagerProvider, bool>(
      (p) =>
          p.forceHighlightedPaths.contains(file.path) ||
          (p.enableFolderHighlight && p.highlightedPaths.contains(file.path)),
    );

    final child = Card(
      color: isSelected
          ? theme.colorScheme.primaryContainer.withValues(alpha: 0.4)
          : theme.colorScheme.surface,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: isSelected
              ? theme.colorScheme.primary
              : theme.dividerColor.withValues(alpha: 0.1),
          width: isSelected ? 1.5 : 1.0,
        ),
      ),
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        borderRadius: BorderRadius.circular(16),
        child: Stack(
          children: [
            Align(
              alignment: Alignment.center,
              child: SingleChildScrollView(
                physics: const NeverScrollableScrollPhysics(),
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: (8.0 * itemPaddingMultiplier).clamp(2.0, 16.0),
                    vertical: (8.0 * itemPaddingMultiplier).clamp(2.0, 16.0),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          GestureDetector(
                            onTap: onIconTap ?? onLongPress,
                            child: Stack(
                              children: [
                                if (file.isEncrypted)
                                  Positioned(
                                    left: 0,
                                    top: 0,
                                    child: Container(
                                      padding: EdgeInsets.all(2 * (1 + (iconScale - 1) * 0.3)),
                                      decoration: BoxDecoration(
                                        color: theme.colorScheme.primary,
                                        borderRadius: BorderRadius.only(
                                          topLeft: Radius.circular(16),
                                          bottomRight: Radius.circular(8),
                                        ),
                                      ),
                                      child: Icon(
                                        Icons.lock,
                                        size: 10 * (1 + (iconScale - 1) * 0.3),
                                        color: Colors.white,
                                      ),
                                    ),
                                  ),
                                Container(
                                  width: 48 * iconScale,
                                  height: 48 * iconScale,
                                  decoration: BoxDecoration(
                                    color: isSelected
                                        ? theme.colorScheme.primary
                                        : iconColor.withValues(alpha: 0.1),
                                    borderRadius: BorderRadius.circular(16),
                                  ),
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(16),
                                    child: _MediaThumbnail(
                                      file: file,
                                      iconScale: iconScale,
                                      isSelected: isSelected,
                                      iconColor: iconColor,
                                      connection: connection,
                                    ),
                                  ),
                                ),
                                if (file.isRemote &&
                                    context.select<FileManagerProvider, bool>(
                                      (p) => p.effectiveShowRemoteCloudBadge,
                                    ))
                                  RemoteCloudBadge(
                                    size: 12 * (1 + (iconScale - 1) * 0.3),
                                  ),
                              ],
                            ),
                          ),
                          // Installation package: The "Installed/Not Installed" logo is displayed directly below the icon.
                          if (!file.isEncrypted &&
                              !file.isRemote &&
                              FileUtils.isInstallPackage(displayPath)) ...[
                            const SizedBox(height: 3),
                            InstallStatusBadge(
                              path: file.path,
                              size: file.size,
                              modifiedMs: file.modified.millisecondsSinceEpoch,
                              scale: iconScale,
                              maxWidth: 48 * iconScale,
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (PinService.isPinned(file.path)) ...[
                            Icon(
                              Icons.push_pin_rounded,
                              size: 12 * (1 + (iconScale - 1) * 0.3),
                              color: Colors.orange,
                            ),
                            const SizedBox(width: 4),
                          ],
                          Flexible(
                            child: Text(
                              file.name,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.bold,
                                fontSize: 13.5 * (1 + (iconScale - 1) * 0.3),
                              ),
                              textAlign: TextAlign.center,
                              maxLines:
                                  context.select<FileManagerProvider, bool>(
                                    (p) => p.adaptiveMultiLineNames,
                                  )
                                  ? 3
                                  : 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        FileUtils.formatBytes(file.size, 1),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.textTheme.bodySmall?.color?.withValues(alpha:
                            0.6,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (isSelected)
              Positioned(
                top: 8,
                left: 8,
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primary,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Broken.tick_circle,
                    size: 16,
                    color: theme.colorScheme.onPrimary,
                  ),
                ),
              )
            else if (PinService.isPinned(file.path))
              Positioned(
                top: 8,
                left: 8,
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Colors.orange.withValues(alpha: 0.9),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.push_pin_rounded,
                    size: 12,
                    color: Colors.white,
                  ),
                ),
              ),
            if (!isSelected && !hideActionMenu)
              Positioned(
                top: 0,
                right: 0,
                child: IconButton(
                  icon: const Icon(Icons.more_vert, size: 16),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  onPressed: () {
                    FileActionSheet.show(
                      context,
                      onAction,
                      isArchive: isArchive,
                      openWith: !file.isDirectory,
                      showShare: !file.isRemote,
                      // Encryption/decryption items will be displayed only when filePath is passed; remote encrypted files will display "Decryption Download" accordingly.
                      filePath: file.path,
                      isEncrypted: file.isEncrypted,
                      isPinned: PinService.isPinned(file.path),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );

    return LiquidPressable(pressScale: 1.02, child: Stack(
      children: [
        child,
        Positioned.fill(
          child: IgnorePointer(
            child: AnimatedOpacity(
              duration: const Duration(milliseconds: 500),
              opacity: isHighlighted ? 1.0 : 0.0,
              child: Container(
                margin: const EdgeInsets.all(4.0),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primary.withValues(alpha: 0.06),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: theme.colorScheme.primary.withValues(alpha: 0.25),
                    width: 1.5,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    ));
  }
}

class _MediaThumbnail extends StatefulWidget {
  final FileItemModel file;
  final double iconScale;
  final bool isSelected;
  final Color iconColor;
  final NetworkConnectionModel? connection;

  const _MediaThumbnail({
    required this.file,
    required this.iconScale,
    required this.isSelected,
    required this.iconColor,
    this.connection,
  });

  @override
  State<_MediaThumbnail> createState() => _MediaThumbnailState();
}

class _MediaThumbnailState extends State<_MediaThumbnail> {
  static final Map<String, Uint8List?> _apkIconCache = {};

  // Icon cache upper limit: APK Each icon can range from several KB to dozens of KB. The number of entries is capped to prevent extreme scenarios.
  // (Tens of thousands of APK directories) The memory grows infinitely; when the limit is exceeded, the oldest written entry is discarded.
  static void _apkIconCachePut(String path, Uint8List? bytes) {
    if (!_apkIconCache.containsKey(path) && _apkIconCache.length >= 500) {
      _apkIconCache.remove(_apkIconCache.keys.first);
    }
    _apkIconCache[path] = bytes;
  }

  Uint8List? _videoThumb;
  Uint8List? _audioThumb;
  Uint8List? _apkIcon;
  Uint8List? _remoteThumb; // Remote file thumbnail

  String get _displayPath => widget.file.displayPath;

  @override
  void initState() {
    super.initState();
    // Delay execution until the first frame to obtain context
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // Remote file priority processing
      if (widget.file.isRemote &&
          PreferencesService.getRemoteMediaThumbnailPreview()) {
        _loadRemoteThumbnail();
        return;
      }
      if (FileUtils.isVideo(_displayPath)) {
        _loadVideoThumb();
      } else if (FileUtils.isAudio(_displayPath)) {
        _loadAudioThumb();
      } else if (FileUtils.canExtractApkIcon(_displayPath)) {
        _loadApkIcon();
      } else if (FileUtils.isSvg(_displayPath)) {
        // SVG Local files do not need to be preloaded, SvgPicture.file will be rendered directly
      }
    });
  }

  @override
  void didUpdateWidget(covariant _MediaThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Any change in path, modification time or size indicates that the file content has been changed and the old thumbnails must be cleared and regenerated.
    // Just judging the path is not enough: after the file with the same name is deleted and rebuilt, the path remains unchanged but the content has changed, and the old thumbnail will be reused incorrectly.
    final fileChanged =
        widget.file.path != oldWidget.file.path ||
        widget.file.modified != oldWidget.file.modified ||
        widget.file.size != oldWidget.file.size;
    if (fileChanged) {
      setState(() {
        _videoThumb = null;
        _audioThumb = null;
        _apkIcon = null;
        _remoteThumb = null;
      });
      // Remote file priority processing
      if (widget.file.isRemote &&
          PreferencesService.getRemoteMediaThumbnailPreview()) {
        _loadRemoteThumbnail();
        return;
      }
      if (FileUtils.isVideo(_displayPath)) {
        _loadVideoThumb();
      } else if (FileUtils.isAudio(_displayPath)) {
        _loadAudioThumb();
      } else if (FileUtils.canExtractApkIcon(_displayPath)) {
        _loadApkIcon();
      } else if (FileUtils.isSvg(_displayPath)) {
        // SVG Local files do not need to be preloaded, SvgPicture.file will be rendered directly
      }
    }
  }

  Future<void> _loadApkIcon() async {
    final path = widget.file.path;
    if (_apkIconCache.containsKey(path)) {
      final cachedIcon = _apkIconCache[path];
      if (mounted && cachedIcon != null) {
        setState(() {
          _apkIcon = cachedIcon;
        });
      }
      return;
    }
    try {
      final iconBytes = await AppManagerService.getApkIcon(path);
      _apkIconCachePut(path, iconBytes);
      if (mounted && iconBytes != null) {
        setState(() {
          _apkIcon = iconBytes;
        });
      }
    } catch (_) {}
  }

  Future<void> _loadAudioThumb() async {
    if (!mounted) return;
    try {
      final mediaProvider = context.read<MediaProvider>();
      final match = mediaProvider.audios
          .where((s) => s.data == widget.file.path)
          .firstOrNull;
      if (match != null) {
        final artwork = await OnAudioQuery().queryArtwork(
          match.id,
          ArtworkType.AUDIO,
          size: 200,
          quality: 60,
        );
        if (mounted && artwork != null && artwork.isNotEmpty) {
          setState(() {
            _audioThumb = artwork;
          });
        }
      }
    } catch (_) {}
  }

  Future<void> _loadVideoThumb() async {
    if (!mounted) return;
    try {
      // Shared video AssetEntity query (only fetched once globally, hit by path) to avoid each tile having its own
      // getAssetListRange(0,1000) triggers tens of thousands of concurrent native media under large storage (tens of thousands of videos)
      // The query fills up the device thread, discards input, and freezes playback startup.
      final matchedAsset = await MediaProvider.getVideoAssetByPath(
        widget.file.path,
      );
      if (matchedAsset != null) {
        final thumbData = await MediaProvider.runBoundedThumb(
          () => matchedAsset.thumbnailDataWithSize(
            const ThumbnailSize.square(300),
            quality: 80,
          ),
        );
        if (mounted && thumbData != null && thumbData.isNotEmpty) {
          setState(() {
            _videoThumb = thumbData;
          });
          return;
        }
      }

      // Fallback: The file is not in the system album (download directory, NAS mounting directory, etc.),
      // Generate the first frame thumbnail directly from the file path through the native MediaMetadataRetriever.
      final thumbBytes = await MediaThumbnailService.generateVideoThumbnail(
        widget.file.path,
      );
      if (mounted && thumbBytes != null && thumbBytes.isNotEmpty) {
        setState(() {
          _videoThumb = thumbBytes;
        });
      }
    } catch (_) {}
  }

  Future<void> _loadRemoteThumbnail() async {
    if (!mounted) return;
    // Respect the "Remote Media Thumbnails" switch: no remote thumbnail downloads will be initiated after it is turned off.
    if (!PreferencesService.getRemoteMediaThumbnailPreview()) return;
    try {
      final provider = context.read<FileManagerProvider>();
      final activeTab = provider.activeTab;
      if (activeTab.remoteClient == null) return;
      final client = activeTab.remoteClient!;
      // The remote encryption entry [path] is the ciphertext virtual path (cryptremote://...). The remote client only recognizes the full path of the backend ciphertext.
      // Therefore, downloading must use [remoteSource.path] (consistent with the unified writing method of download/copy in provider).
      final dlPath = widget.file.remoteSource?.path ?? widget.file.path;

      // Thumbnail cache directory (moved to.nomedia to avoid being indexed by the media library)
      final thumbDir = await MediaThumbnailService.getThumbDir();
      // Add the connection identifier + modified + size to the cache file name:
      // ① The connection identifier distinguishes different remote connections (the same path/modification time/size will also cause cross-connection);
      // ② modified/size Delete and rebuild files with the same name.
      final thumbName = MediaThumbnailService.remoteThumbName(
        widget.connection?.id,
        widget.file.path,
        widget.file.modified,
        widget.file.size,
      );
      final thumbPath = p.join(thumbDir.path, thumbName);
      final thumbFile = File(thumbPath);

      if (await thumbFile.exists()) {
        final bytes = await thumbFile.readAsBytes();
        if (mounted && bytes.isNotEmpty) {
          if (FileUtils.isVideo(_displayPath)) {
            setState(() => _videoThumb = bytes);
          } else if (FileUtils.isAudio(_displayPath)) {
            setState(() => _audioThumb = bytes);
          } else {
            setState(() => _remoteThumb = bytes);
          }
        }
        return;
      }

      final tempDir = await getTemporaryDirectory();
      final ext = FileUtils.effectiveExtensionWithDot(widget.file.name);
      final tempPath = p.join(
        tempDir.path,
        MediaThumbnailService.uniqueTempName(ext),
      );

      try {
        final isVideo = FileUtils.isVideo(_displayPath);
        final isAudio = FileUtils.isAudio(_displayPath);

        // Video thumbnail: Take the unified entrance (head detection + optional full download), list / grid /
        // The three compact views share the same set of logic to avoid behavior drift.
        if (isVideo) {
          final thumbBytes =
              await MediaThumbnailService.generateRemoteVideoThumbnail(
            client: client,
            remotePath: dlPath,
            fileSize: widget.file.size,
            ext: ext,
          );
          if (thumbBytes != null && thumbBytes.isNotEmpty) {
            await thumbFile.writeAsBytes(thumbBytes, flush: true);
            if (mounted) setState(() => _videoThumb = thumbBytes);
          }
          return;
        }

        // Picture/SVG Complete download; audio only takes the header (embedded cover is usually in the first few KB~several MB).
        await MediaThumbnailService.downloadThumbnailFile(
          client: client,
          remotePath: dlPath,
          localPath: tempPath,
          fileSize: widget.file.size,
          useRange: isAudio,
        );

        // SVG file: read byte content for SvgPicture.memory rendering
        if (ext == '.svg') {
          final bytes = await File(tempPath).readAsBytes();
          if (mounted && bytes.isNotEmpty) {
            setState(() => _remoteThumb = bytes);
          }
          return;
        }

        // Image: Thumbnail cache compressed to 512px on longest side.
        // Direct storage of the original image will cause the cache to expand to the size of the original image and make the second opening read/decode slow;
        // When decoding fails (HEIC/oversized/damaged), it will automatically fall back to the original image and save it directly, and the function will not be degraded.
        if ([
          '.jpg',
          '.jpeg',
          '.png',
          '.gif',
          '.webp',
          '.bmp',
          '.heic',
        ].contains(ext)) {
          // Thumbnails are not automatically downloaded for very large images (>8MB): downloading the original image in its entirety is too slow and will occupy the space
          // The global queue drags the entire screen thumbnail until timeout. The list retains placeholder icons, which can only be viewed when you click to preview
          // Download the original image in full.
          if (widget.file.size > MediaThumbnailService.kRemoteThumbMaxBytes) {
            return;
          }
          final bytes = await MediaThumbnailService.makeImageThumbBytes(
            tempPath,
            thumbPath,
          );
          if (mounted && bytes.isNotEmpty) {
            setState(() => _remoteThumb = bytes);
          }
          return;
        } else if (isAudio) {
          // Audio thumbnails: extract inline covers via native MediaMetadataRetriever
          final thumbBytes = await MediaThumbnailService.generateAudioThumbnail(
            tempPath,
          );
          if (thumbBytes != null && thumbBytes.isNotEmpty) {
            await thumbFile.writeAsBytes(thumbBytes, flush: true);
            if (mounted) setState(() => _audioThumb = thumbBytes);
          }
        }

        if (await thumbFile.exists()) {
          final bytes = await thumbFile.readAsBytes();
          if (mounted && bytes.isNotEmpty) {
            if (FileUtils.isVideo(_displayPath)) {
              setState(() => _videoThumb = bytes);
            } else if (FileUtils.isAudio(_displayPath)) {
              setState(() => _audioThumb = bytes);
            } else {
              setState(() => _remoteThumb = bytes);
            }
          }
        }
      } finally {
        // Clean temporary files
        try {
          await File(tempPath).delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// The bottom icon when there is no thumbnail: the icon is at the top and the format label is at
  /// the bottom (reference design consistent with the compressed package/document). The
  /// installation package uses the Android robot icon; pictures/videos/audio use their respective
  /// types of icons and mark the format (MP4/MP3/JPG, etc.). Only called when the thumbnail is
  /// unavailable - once the thumbnail is obtained, the upper layer has given priority to returning
  /// the thumbnail.
  Widget _noThumbIcon() {
    final path = _displayPath;
    final color = widget.iconColor;
    final scale = widget.iconScale;
    if (FileUtils.isInstallPackage(path)) {
      return FileTypeIcon(
        icon: Icons.android_rounded,
        label: FileUtils.getInstallPackageTypeLabel(path),
        color: color,
        iconScale: scale,
      );
    }
    if (FileUtils.isVideo(path)) {
      return FileTypeIcon(
        icon: Broken.video,
        label: FileUtils.getVideoTypeLabel(path),
        color: color,
        iconScale: scale,
      );
    }
    if (FileUtils.isAudio(path)) {
      return FileTypeIcon(
        icon: Broken.music,
        label: FileUtils.getAudioTypeLabel(path),
        color: color,
        iconScale: scale,
      );
    }
    if (FileUtils.isImage(path)) {
      return FileTypeIcon(
        icon: Broken.image,
        label: FileUtils.getImageTypeLabel(path),
        color: color,
        iconScale: scale,
      );
    }
    // Unknown format: gray file icon + question mark in the middle
    return UnknownFileIcon(size: 28 * scale);
  }

  @override
  Widget build(BuildContext context) {
    final showMediaPreviews =
        context.select<FileManagerProvider, bool>((p) => p.showMediaPreviews) &&
        // Remote files are additionally controlled by the "Remote Media Thumbnail" switch
        (!widget.file.isRemote ||
            PreferencesService.getRemoteMediaThumbnailPreview());
    final isImg = FileUtils.isImage(_displayPath);
    final isVid = FileUtils.isVideo(_displayPath);
    final isAud = FileUtils.isAudio(_displayPath);
    final isApk = FileUtils.canExtractApkIcon(_displayPath);

    if (widget.isSelected) {
      return Icon(
        Broken.tick_circle,
        color: Theme.of(context).colorScheme.onPrimary,
        size: 28 * widget.iconScale,
      );
    }

    // Compressed package: display custom icons with format tags
    if (FileUtils.isArchive(_displayPath)) {
      return ArchiveTypeIcon(
        label: FileUtils.getArchiveTypeLabel(_displayPath),
        color: widget.iconColor,
        iconScale: widget.iconScale,
      );
    }

    // Documentation: Show custom icons with formatting tags
    if (FileUtils.isDocument(_displayPath)) {
      return FileTypeIcon(
        icon: FileUtils.getIconForFile(_displayPath),
        label: FileUtils.getDocumentTypeLabel(_displayPath),
        color: widget.iconColor,
        iconScale: widget.iconScale,
      );
    }

    if (!showMediaPreviews) {
      if (isImg) {
        return FileTypeIcon(
          icon: Broken.image,
          label: FileUtils.getImageTypeLabel(_displayPath),
          color: widget.iconColor,
          iconScale: widget.iconScale,
        );
      }
      return _noThumbIcon();
    }

    if (isApk && _apkIcon != null) {
      return Image.memory(
        _apkIcon!,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        cacheWidth: 160,
        cacheHeight: 160,
        errorBuilder: (context, error, stackTrace) => _noThumbIcon(),
      );
    }

    if (isImg && widget.file.size > 16) {
      // SVG requires special handling (supports local and remote)
      if (FileUtils.isSvg(_displayPath)) {
        // Remote SVG uses downloaded cached bytes
        if (widget.file.isRemote && _remoteThumb != null) {
          return SvgPicture.memory(
            _remoteThumb!,
            fit: BoxFit.cover,
            placeholderBuilder: (context) => FileTypeIcon(
              icon: Broken.image,
              label: FileUtils.getImageTypeLabel(_displayPath),
              color: widget.iconColor,
              iconScale: widget.iconScale,
            ),
          );
        }
        return SvgPicture.file(
          File(widget.file.path),
          fit: BoxFit.cover,
          placeholderBuilder: (context) => FileTypeIcon(
            icon: Broken.image,
            label: FileUtils.getImageTypeLabel(_displayPath),
            color: widget.iconColor,
            iconScale: widget.iconScale,
          ),
        );
      }
      if (_displayPath.toLowerCase().endsWith('.avif')) {
        return AvifImage.file(
          File(widget.file.path),
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          errorBuilder: (context, error, stackTrace) => FileTypeIcon(
            icon: Broken.image,
            label: FileUtils.getImageTypeLabel(_displayPath),
            color: widget.iconColor,
            iconScale: widget.iconScale,
          ),
        );
      }
      // Remote images preferentially use downloaded thumbnail cache
      if (widget.file.isRemote && _remoteThumb != null) {
        return Image.memory(
          _remoteThumb!,
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          cacheWidth: 160,
          cacheHeight: 160,
          errorBuilder: (context, error, stackTrace) => FileTypeIcon(
            icon: Broken.image,
            label: FileUtils.getImageTypeLabel(_displayPath),
            color: widget.iconColor,
            iconScale: widget.iconScale,
          ),
        );
      }
      return Image(
        image: imageProviderForFile(File(widget.file.path), cacheWidth: 160),
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (context, error, stackTrace) => FileTypeIcon(
          icon: Broken.image,
          label: FileUtils.getImageTypeLabel(_displayPath),
          color: widget.iconColor,
          iconScale: widget.iconScale,
        ),
      );
    }

    // SVG file (covering when isImg returns false)
    if (FileUtils.isSvg(_displayPath)) {
      if (widget.file.isRemote && _remoteThumb != null) {
        return SvgPicture.memory(
          _remoteThumb!,
          fit: BoxFit.cover,
          placeholderBuilder: (context) => FileTypeIcon(
            icon: Broken.image,
            label: FileUtils.getImageTypeLabel(_displayPath),
            color: widget.iconColor,
            iconScale: widget.iconScale,
          ),
        );
      }
      return SvgPicture.file(
        File(widget.file.path),
        fit: BoxFit.cover,
        placeholderBuilder: (context) => FileTypeIcon(
          icon: Broken.image,
          label: FileUtils.getImageTypeLabel(_displayPath),
          color: widget.iconColor,
          iconScale: widget.iconScale,
        ),
      );
    }

    if (isVid && _videoThumb != null) {
      // Display the video thumbnail completely without superimposing the video icon in the center (cleaner look and feel)
      return Image.memory(
        _videoThumb!,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        cacheWidth: 160,
        cacheHeight: 160,
        errorBuilder: (context, error, stackTrace) => Icon(
          Broken.video,
          color: widget.iconColor,
          size: 28 * widget.iconScale,
        ),
      );
    }

    if (isAud && _audioThumb != null) {
      return Stack(
        fit: StackFit.expand,
        children: [
          Image.memory(
            _audioThumb!,
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
            cacheWidth: 160,
            cacheHeight: 160,
            errorBuilder: (context, error, stackTrace) => Icon(
              Broken.music,
              color: widget.iconColor,
              size: 28 * widget.iconScale,
            ),
          ),
          Center(
            child: Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.6),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Broken.music,
                color: Colors.white,
                size: 16 * widget.iconScale,
              ),
            ),
          ),
        ],
      );
    }

    return _noThumbIcon();
  }
}
