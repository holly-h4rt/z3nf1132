import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../models/network_connection_model.dart';
import '../../services/heif_image_provider.dart';
import 'package:flutter_avif/flutter_avif.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import '../../models/file_item_model.dart';
import '../../core/utils.dart';
import '../../core/restricted_path_variant.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../services/pin_service.dart';
import '../../services/app_manager_service.dart';
import '../../services/preferences_service.dart';
import '../../services/media_thumbnail_service.dart';
import '../../providers/media_provider.dart';
import '../../providers/file_manager_provider.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'file_action_dialogs.dart';
import 'archive_type_icon.dart';
import 'file_type_icon.dart';
import 'unknown_file_icon.dart';
import 'remote_cloud_badge.dart';
import 'install_status_badge.dart';
import 'liquid_pressable.dart';

// SVG Thumbnail cache
class FileItem extends StatelessWidget {
  final FileItemModel file;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onIconTap;
  final Function(String) onAction;
  final bool isSelected;
  final double iconScale;
  final double itemPaddingMultiplier;
  final bool showShowInLocationOption;
  final bool showOpenWithOption;
  // Whether to render the "More Actions" button in the upper right corner. File Picker (InternalFilePickerScreen)
  // Pass false when reusing this component - the selector will not be renamed/deleted/set as homepage.
  final bool showActionMenu;
  final NetworkConnectionModel? connection;

  const FileItem({
    super.key,
    required this.file,
    required this.onTap,
    this.onLongPress,
    this.onIconTap,
    required this.onAction,
    this.isSelected = false,
    this.iconScale = 1.0,
    this.itemPaddingMultiplier = 1.0,
    this.showShowInLocationOption = false,
    this.showOpenWithOption = false,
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

    final cardMargin = EdgeInsets.symmetric(
      horizontal: (16 * itemPaddingMultiplier).clamp(4.0, 32.0),
      vertical: (4 * itemPaddingMultiplier).clamp(-4.0, 16.0),
    );

    final child = Card(
      margin: cardMargin,
      color: isSelected
          ? theme.colorScheme.primaryContainer.withValues(alpha: 0.4)
          : theme.colorScheme.surface,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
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
        borderRadius: BorderRadius.circular(12),
        child: Stack(
          children: [
            Padding(
              padding: EdgeInsets.all(
                (12.0 * itemPaddingMultiplier).clamp(4.0, 24.0),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      GestureDetector(
                        onTap: onIconTap ?? onLongPress,
                        child: Stack(
                          children: [
                            Container(
                              width: 48 * iconScale,
                              height: 48 * iconScale,
                              decoration: BoxDecoration(
                                color: isSelected
                                    ? theme.colorScheme.primary
                                    : iconColor.withValues(alpha: 0.1),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(12),
                                child: MediaThumbnail(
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
                            if (file.isEncrypted)
                              Positioned(
                                left: 0,
                                top: 0,
                                child: Container(
                                  padding: EdgeInsets.all(2 * (1 + (iconScale - 1) * 0.3)),
                                  decoration: BoxDecoration(
                                    color: theme.colorScheme.primary,
                                    borderRadius: BorderRadius.only(
                                      topLeft: Radius.circular(12),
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
                          ],
                        ),
                      ),
                      // Installation package: The "Installed/Not Installed" logo is displayed directly below the icon.
                      // Encrypted files cannot read the package content, and remote files cannot be parsed locally, so they are skipped.
                      if (!file.isEncrypted &&
                          !file.isRemote &&
                          FileUtils.isInstallPackage(displayPath)) ...[
                        const SizedBox(height: 4),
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
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            if (PinService.isPinned(file.path)) ...[
                              Icon(
                                Icons.push_pin_rounded,
                                size: 14 * (1 + (iconScale - 1) * 0.3),
                                color: Colors.orange,
                              ),
                              const SizedBox(width: 6),
                            ],
                            Expanded(
                              child: Text(
                                file.name,
                                style: theme.textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 15 * (1 + (iconScale - 1) * 0.3),
                                ),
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
                        // issue #83: Only rely on these two display settings (select), no longer complete
                        // provider Consumer - any notifyListeners such as selection/progress etc.
                        // All visible items in the scroll will be reconstructed, and low-end machines will obviously drop frames.
                        Builder(builder: (context) {
                          final hideTimeAndDate =
                              context.select<FileManagerProvider, bool>(
                            (p) => p.hideTimeAndDate,
                          );
                          final use24Hour =
                              context.select<FileManagerProvider, bool>(
                            (p) => p.use24HourFormat,
                          );
                          return Row(
                            children: [
                              if (!hideTimeAndDate) ...[
                                Expanded(
                                  child: Text(
                                    FileUtils.formatDateShort(
                                      file.modified,
                                      use24Hour: use24Hour,
                                    ),
                                    style: theme.textTheme.bodySmall
                                        ?.copyWith(
                                          color: theme
                                              .textTheme
                                              .bodySmall
                                              ?.color
                                              ?.withValues(alpha: 0.6),
                                        ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const SizedBox(width: 8),
                              ],
                              // Under the dual-window narrow panel, the date (Expanded) + file size will be squeezed into
                              // On the three-dot menu in the upper right corner; add elastic shrink and ellipsis to the size.
                              // Avoid text overflowing the reserved area and overlapping the menu.
                              Flexible(
                                child: Text(
                                  FileUtils.formatBytes(file.size, 2),
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.textTheme.bodySmall?.color
                                        ?.withValues(alpha: 0.6),
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          );
                        }),
                      ],
                    ),
                  ),
                  if (!hideActionMenu)
                    const SizedBox(width: 32)
                  else
                    _TrailingInfoWidget(
                      isFolder: file.isDirectory,
                      item: file,
                      iconScale: iconScale,
                    ),
                ],
              ),
            ),
            if (!hideActionMenu)
              Positioned(
                top: 0,
                right: 0,
                child: IconButton(
                  icon: const Icon(Icons.more_vert, size: 18),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 32,
                  ),
                  onPressed: () {
                    FileActionSheet.show(
                      context,
                      onAction,
                      isArchive: isArchive,
                      showInLocation: showShowInLocationOption,
                      openWith: showOpenWithOption && !file.isDirectory,
                      showShare: !file.isRemote,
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
                margin: cardMargin,
                decoration: BoxDecoration(
                  color: theme.colorScheme.primary.withValues(alpha: 0.06),
                  borderRadius: BorderRadius.circular(12),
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

class MediaThumbnail extends StatefulWidget {
  final FileItemModel file;
  final double iconScale;
  final bool isSelected;
  final Color iconColor;
  final NetworkConnectionModel? connection;

  const MediaThumbnail({
    required this.file,
    required this.iconScale,
    required this.isSelected,
    required this.iconColor,
    this.connection,
  });

  @override
  State<MediaThumbnail> createState() => _MediaThumbnailState();
}

class _MediaThumbnailState extends State<MediaThumbnail> {
  static final Map<String, Uint8List?> _apkIconCache = {};

  // Icon cache upper limit: APK Each icon can range from several KB to dozens of KB. The number of entries is capped to prevent extreme scenarios.
  // (Tens of thousands of APK directories) The memory grows infinitely; when the limit is exceeded, the oldest written entry is discarded.
  static void _apkIconCachePut(String path, Uint8List? bytes) {
    if (!_apkIconCache.containsKey(path) && _apkIconCache.length >= 500) {
      _apkIconCache.remove(_apkIconCache.keys.first);
    }
    _apkIconCache[path] = bytes;
  }

  /// The path to a restricted directory file that is readable within the app process (see
  /// resolveReadablePath). Asynchronous parsing, after the parsing is completed, setState allows
  /// the image thumbnail to be reconstructed using the variant path.
  String _readablePath = '';
  Future<String> _readablePathFuture = Future.value('');

  /// Prepare readable paths: zero-width channels/normal paths are released immediately, clean
  /// restricted paths are detected asynchronously.
  void _prepareReadablePath() {
    _readablePath = '';
    final future = resolveReadablePath(widget.file.path);
    _readablePathFuture = future;
    future.then((resolved) {
      // Discard the results of the old future when quickly switching files to avoid overwriting the new path.
      if (!mounted || _readablePathFuture != future) return;
      if (resolved != _readablePath) {
        setState(() => _readablePath = resolved);
      }
    });
  }

  /// The actual path used to read the icon/thumbnail (clean restricted paths will be replaced with
  /// readable variants).
  String get _readPath =>
      _readablePath.isEmpty ? widget.file.path : _readablePath;

  Uint8List? _videoThumb;
  Uint8List? _audioThumb;
  Uint8List? _apkIcon;
  Uint8List? _remoteThumb; // Remote file thumbnail

  /// The display path used for icon/type judgment (the real file name after decryption is used for
  /// remote encryption).
  String get _displayPath => widget.file.displayPath;

  @override
  void initState() {
    super.initState();
    // Delay execution until the first frame to obtain context
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _prepareReadablePath();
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
        // But remote SVG needs to download bytes in _loadRemoteThumbnail
      }
    });
  }

  @override
  void didUpdateWidget(covariant MediaThumbnail oldWidget) {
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
      _prepareReadablePath();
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

  /// Load remote file thumbnail
  Future<void> _loadRemoteThumbnail() async {
    if (!mounted) return;
    // Respect the "Remote Media Thumbnails" switch: no remote thumbnail downloads will be initiated after it is turned off.
    if (!PreferencesService.getRemoteMediaThumbnailPreview()) return;
    try {
      final remoteSource = widget.file.remoteSource;
      if (remoteSource == null) return;
      // The remote encryption entry [path] is the ciphertext virtual path (cryptremote://...). The remote client only recognizes the full path of the backend ciphertext.
      // Therefore, downloading must use [remoteSource.path] (consistent with the unified writing method of download/copy in provider).
      final dlPath = remoteSource.path;

      // Get remoteClient from widget tree
      final provider = context.read<FileManagerProvider>();
      final activeTab = provider.activeTab;
      if (activeTab.remoteClient == null) return;

      final client = activeTab.remoteClient!;

      // Construct thumbnail cache path (migrated to.nomedia to avoid being indexed by the media library)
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

      // Check cache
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

      // Download to temporary directory
      Directory tempDir;
      try {
        tempDir = Directory('/storage/emulated/0/Z3nF113/cache/temp');
        if (!tempDir.existsSync()) tempDir.createSync(recursive: true);
      } catch (_) {
        final appDir = await getApplicationDocumentsDirectory();
        tempDir = Directory(p.join(appDir.path, 'Z3nF113', 'cache', 'temp'));
        if (!tempDir.existsSync()) tempDir.createSync(recursive: true);
      }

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
    } catch (e) {
      debugPrint('Remote thumbnail loading failed: $e');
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
      // Variant path resolution may not be completed yet, wait for it to complete before retrieving the actual readable path.
      await _readablePathFuture;
      final iconBytes = await AppManagerService.getApkIcon(_readPath);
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
      // O(1) path table lookup (previously where().firstOrNull full table scan for each item, O(n²))
      final match = mediaProvider.audioByPath(widget.file.path);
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
    // mediaProvider.videos returns File (file system scan), not AssetEntity.
    // Unable to get thumbnail with ThumbnailCache.get(asset). Directly use path matching + native generation.
    await _loadVideoThumbFromFile();
  }

  /// Generate thumbnails directly from the video file path without relying on the system media
  /// library/album (the album only contains directories such as DCIM/Movies, and videos that are
  /// not in the album such as the download directory and NAS mount directory use this fallback to
  /// generate thumbnails).
  Future<void> _loadVideoThumbFromFile() async {
    if (!mounted) return;
    try {
      final cleanPath = widget.file.path;
      // Variant path resolution may not be completed yet, wait for it to complete before retrieving the actual readable path.
      await _readablePathFuture;
      final readPath = _readPath;
      final file = File(readPath);
      if (!await file.exists()) return;

      // Shared video AssetEntity query (only fetched once globally, hit by path) to avoid each tile having its own
      // getAssetListRange(0,1000) triggers tens of thousands of concurrent native media under large storage (tens of thousands of videos)
      // The query fills up the device thread, discards input, and freezes playback startup.
      final matchedAsset = await MediaProvider.getVideoAssetByPath(cleanPath);
      if (matchedAsset != null) {
        final thumbData = await MediaProvider.runBoundedThumb(
          () => matchedAsset.thumbnailDataWithSize(
            const ThumbnailSize.square(300),
            quality: 80,
          ),
        );
        if (mounted && thumbData != null && thumbData.isNotEmpty) {
          setState(() => _videoThumb = thumbData);
          return;
        }
      }

      // Fallback 2: The file is not in the system album (download directory, NAS mounting directory, etc.),
      // Generate the first frame thumbnail directly from the file path through the native MediaMetadataRetriever.
      final thumbBytes = await MediaThumbnailService.generateVideoThumbnail(
        readPath,
      );
      if (mounted && thumbBytes != null && thumbBytes.isNotEmpty) {
        setState(() => _videoThumb = thumbBytes);
      }
    } catch (_) {}
  }

  /// The bottom icon when there is no thumbnail: the icon is at the top and the format label is at
  /// the bottom (reference design consistent with the compressed package/document). The
  /// installation package uses the Android robot icon; pictures/videos/audio use their respective
  /// types of icons and mark the format.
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
    // The restricted directory (Shizuku/root channel) returns a clean path, and the actual reading of the app process will be intercepted by FUSE;
    // Render thumbnails with readable variant paths, normal paths/zero-width channels as is.
    final readPath = _readPath;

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
          File(readPath),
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
          File(readPath),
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
        image: imageProviderForFile(File(readPath), cacheWidth: 160),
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
        File(readPath),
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

    // Remote file thumbnail (picture type)
    if (_remoteThumb != null) {
      return Image.memory(
        _remoteThumb!,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        cacheWidth: 160,
        cacheHeight: 160,
        errorBuilder: (context, error, stackTrace) => Icon(
          FileUtils.isVideo(_displayPath) ? Broken.video : Broken.image,
          color: widget.iconColor,
          size: 28 * widget.iconScale,
        ),
      );
    }

    return _noThumbIcon();
  }
}

class _TrailingInfoWidget extends StatelessWidget {
  final bool isFolder;
  final FileItemModel item;
  final double iconScale;

  const _TrailingInfoWidget({
    required this.isFolder,
    required this.item,
    required this.iconScale,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // issue #83: Only select 3 dependent settings, not provider watch——
    // Common paths (operation buttons are not hidden) shrink directly, and notifications such as selection/progress will no longer appear.
    // Trigger this level of reconstruction for each list item.
    final settings = context.select(
      (FileManagerProvider p) => (
        hideMenu: p.hideActionMenuButtons,
        option: p.trailingInfoType,
        use24: p.use24HourFormat,
      ),
    );
    if (!settings.hideMenu) return const SizedBox.shrink();

    final option = settings.option;
    if (option == 'none') return const SizedBox.shrink();
    final provider = context.read<FileManagerProvider>();

    if (option == 'dateTime') {
      return Padding(
        padding: const EdgeInsets.only(left: 8.0),
        child: Text(
          FileUtils.formatDate(
            item.modified,
            use24Hour: settings.use24,
          ),
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.textTheme.bodySmall?.color?.withValues(alpha: 0.5),
            fontSize: 12.0 * (1 + (iconScale - 1) * 0.3),
          ),
        ),
      );
    }

    if (option == 'sizeAndCount') {
      if (!isFolder) {
        return Padding(
          padding: const EdgeInsets.only(left: 8.0),
          child: Text(
            FileUtils.formatBytes(item.size, 1),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.textTheme.bodySmall?.color?.withValues(alpha: 0.5),
              fontSize: 12.0 * (1 + (iconScale - 1) * 0.3),
            ),
          ),
        );
      } else {
        return FutureBuilder<int>(
          future: provider.getFolderItemCount(item.path),
          builder: (context, snapshot) {
            final count = snapshot.data;
            String label = '...';
            if (count != null && count >= 0) {
              label = count == 1 ? '1 item' : '$count items';
            }
            return Padding(
              padding: const EdgeInsets.only(left: 8.0),
              child: Text(
                label,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.textTheme.bodySmall?.color?.withValues(alpha: 0.5),
                  fontSize: 12.0 * (1 + (iconScale - 1) * 0.3),
                ),
              ),
            );
          },
        );
      }
    }

    return const SizedBox.shrink();
  }
}
