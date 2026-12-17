import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'package:auto_size_text/auto_size_text.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:mime/mime.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:flutter_avif/flutter_avif.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import '../../providers/media_provider.dart';
import '../../providers/file_manager_provider.dart';
import '../../core/icon_fonts/broken_icons.dart';
import '../../core/utils.dart';
import '../../ui/widgets/file_action_dialogs.dart';
import '../../services/image_edit_service.dart';
import '../../services/heif_image_provider.dart';
import '../../services/preferences_service.dart';
import '../../services/image_metadata_service.dart';
import '../../services/folder_share_service.dart';
import '../../services/recycle_bin_service.dart';
import 'image_editor_screen.dart';
import '../navigation/shell_navigator.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';
import 'package:url_launcher/url_launcher.dart';

final Uint8List _kTransparentImage = Uint8List.fromList([
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1F,
  0x15,
  0xC4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0A,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9C,
  0x63,
  0x00,
  0x01,
  0x00,
  0x00,
  0x05,
  0x00,
  0x01,
  0x0D,
  0x0A,
  0x2D,
  0xB4,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4E,
  0x44,
  0xAE,
  0x42,
  0x60,
  0x82,
]);

class ImageViewerScreen extends StatefulWidget {
  final String imagePath;
  final List<String>? siblingPaths;
  final List<AssetEntity>? siblingAssets;
  final List<dynamic>? siblingItems;
  final String? initialAssetId;

  /// Streaming decryption of encrypted files URL (http://127.0.0.1 address of CryptStreamServer).
  /// When it is not empty, it is directly rendered with NetworkImage, skipping local file
  /// scanning/metainformation reading (no local files).
  final String? streamUrl;

  /// A list of display names in parallel with [siblingPaths] **equal length**.
  ///
  /// The path of the encrypted entry is ciphertext (such as `p8k3m9x...`). Taking basename directly
  /// will put a string of meaningless characters in the title bar; passing it here will display the
  /// decrypted real file name. If it is empty or the length does not match, fall back to taking the
  /// name from the path.
  final List<String>? siblingNames;

  const ImageViewerScreen({
    super.key,
    required this.imagePath,
    this.siblingPaths,
    this.siblingAssets,
    this.siblingItems,
    this.initialAssetId,
    this.streamUrl,
    this.siblingNames,
  });

  @override
  State<ImageViewerScreen> createState() => _ImageViewerScreenState();
}

class _ImageViewerScreenState extends State<ImageViewerScreen> {
  late PageController _pageController;
  List<String> _imageList = [];
  final Map<int, File?> _fileCache = {};
  // Remote pictures (remote://) are downloaded to the local cached File on demand, and the key is the page index.
  final Map<int, File> _remoteCache = {};
  final Set<int> _remoteLoading = {};
  int _currentIndex = 0;
  bool _showUI = true;
  bool _isZoomed = false;
  // View state rotation angle (radians), only for preview, not written back to the file, completed instantly. Reset when switching pictures.
  double _rotation = 0.0;
  // Image display mode: 0=Adapt to width (contained) 1=Adapt to height 2=Original size (top switching, persistence)
  int _fitMode = 0;
  // The original size of the current picture (used to calculate scaling according to height adaptation mode), reset when switching pictures
  Size? _imageSize;
  // The scaleState controller of each page: photo_view will be accompanied by scaleBoundaries in the "unscaled state".
  // Changes automatically recalculate the scale, but if the page that the user has pinched is in the zoomed state, the recalculation will be skipped——
  // Manually reset() when switching display modes to force playback from the current scale to the new mode's initialScale
  // (issue #77: One of the reasons why there is no response when cutting to "original size").
  final Map<int, PhotoViewScaleStateController> _pageScaleStateControllers =
      {};

  // Top information bar
  String? _currentDims;
  String? _currentSizeStr;
  String? _currentFormat;
  String? _currentModified;
  // Upper right corner shooting parameters (EXIF): If there is no EXIF, it is null and the sub-line is not displayed.
  ImageMetadata? _currentExif;
  // Shooting location (GPS latitude and longitude coordinate text): Album AssetEntity or EXIF GPS, otherwise null.
  String? _currentLocationText;
  double? _currentLat;
  double? _currentLng;
  final ImageEditService _editService = ImageEditService.instance;

  @override
  void initState() {
    super.initState();
    _findSiblings();
    _pageController = PageController(initialPage: _currentIndex);
    _preloadAdjacent(_currentIndex);
    _refreshMeta();    _fitMode = PreferencesService.getImageFitMode();
    // Mode 1 requires "screen height/image height"; the "original size" of mode 2 must also be derived using the real size.
    // photo_view's childSize - both modes will fall back to contained when the size is not resolved.
    if (_fitMode == 1 || _fitMode == 2) {
      _resolveCurrentImageSize();
    }
  }

  Future<void> _findSiblings() async {
    if (widget.streamUrl != null) {
      final provided = widget.siblingPaths;
      if (provided == null || provided.isEmpty) {
        // The caller did not provide a sibling list: the encrypted file has no local directory to scan and can only be displayed individually.
        _imageList = [widget.imagePath];
        _currentIndex = 0;
        return;
      }
      // Encryption Directory: The caller has replaced each encrypted entry with a streaming decryption URL (see the provider's
      // `_siblingImagePathsInCurrentTab`), here just press imagePath to set the page number.
      _imageList = List<String>.of(provided);
      // ⚠️ Streaming URL cannot pass `p.normalize` (it will compress `http://` into `http:/`, and it will
      // Perform meaningless processing on `%2F` in query); URL can always be compared according to the **original text**——
      // URL generated by the same virtual path via getStreamUrl is deterministic.
      final idx = _imageList.indexWhere(
        (e) => e.startsWith('http')
            ? e == widget.imagePath
            : _normPath(e) == _normPath(widget.imagePath),
      );
      _currentIndex = idx == -1 ? 0 : idx;
      return;
    }

    if (widget.siblingItems != null && widget.siblingItems!.isNotEmpty) {
      _currentIndex = widget.siblingItems!.indexWhere((e) {
        if (e is AssetEntity) return e.id == widget.initialAssetId;
        if (e is FileSystemEntity) return e.path == widget.imagePath;
        return false;
      });
      if (_currentIndex == -1) _currentIndex = 0;
      return;
    }

    if (widget.siblingAssets != null && widget.siblingAssets!.isNotEmpty) {
      _currentIndex = widget.siblingAssets!.indexWhere(
        (e) => e.id == widget.initialAssetId,
      );
      if (_currentIndex == -1) _currentIndex = 0;
      return;
    }

    if (widget.siblingPaths != null && widget.siblingPaths!.isNotEmpty) {
      _imageList = widget.siblingPaths!;
      _currentIndex = _imageList.indexOf(widget.imagePath);
      if (_currentIndex == -1) _currentIndex = 0;
      return;
    }

    // When I get here, the explanation is "Open the picture directly from the browser page" - the caller did not give a list of brothers, so he can only scan the directory himself.
    // ⚠️ Synchronization first occupies a single frame: `_imageList` If it remains empty during scanning ⇒ `itemCount = 0`
    // ⇒ Nothing is rendered, and all the user sees is "wait for several seconds before the picture appears."
    final currentPath = widget.imagePath;
    _imageList = [currentPath];
    _currentIndex = 0;

    // Closures can only capture local quantities: writing `widget.imagePath` will make the closure implicitly capture `this`,
    // And `this` → `State._element` → the entire mounted Element tree (including `_CustomZone`
    // etc. cannot be sent), `Isolate.run` will throw
    // `ArgumentError: Illegal argument in isolate message: object is unsendable`，
    // The old version used `catch (_)` to swallow it into "1 of 1 and cannot slide left or right".
    final dirPath = File(currentPath).parent.path;
    List<String>? sorted;
    try {
      // List the directory + read the magic number file by file into isolate: DCIM This kind of directory with thousands of files is in the main
      // Synchronous execution of isolate will cause an IO storm, causing obvious lag when opening pictures.
      sorted = await Isolate.run(() => _collectImageSiblings(dirPath, currentPath));
    } catch (_) {
      // Isolate is not available (sandbox/permissions/platform differences): leave it to the main isolate.
      // It's better to go slower than to degenerate into "1 of 1".
      sorted = null;
    }
    sorted ??= await _collectImageSiblingsOnMain(dirPath, currentPath);

    await _applyResolvedList(sorted, currentPath);
  }

  /// Replace the entire list with [sorted] and navigate to the page corresponding to [currentPath].
  ///
  /// ⚠️ Failure in positioning means that this list is not of the same origin as the current file
  /// (for example, when opened from "Recents/Favorites/Search Results"), and it is reduced to a
  /// single file - displaying pictures in the wrong directory is worse than not being able to swipe
  /// left or right.
  Future<void> _applyResolvedList(
    List<String> sorted,
    String currentPath,
  ) async {
    if (!mounted) return;
    _imageList = sorted;
    // Compare using normalized paths: `a/b` and `a\b` point to the same file. Mixing them will cause indexOf mismatch ⇒
    // Duplicates appear in the list and the current page is incorrectly assigned to sheet 0 (again reduced to "1 of N").
    final idx = sorted.indexWhere((e) => _normPath(e) == _normPath(currentPath));
    if (idx == -1) {
      _imageList = [currentPath];
      _currentIndex = 0;
    } else {
      _currentIndex = idx;
    }
    setState(() {});
    // ⚠️ You must wait for the new list frame to be rebuilt before you can jump to the page: At this moment, the PageView only has space.
    // That page, directly `jumpToPage(_currentIndex)` will be clamped back to page 0 ——
    // The performance is "Obviously I scanned more than 40 pictures, but stopped at 1 of 42."
    if (_currentIndex > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_pageController.hasClients) {
          _pageController.jumpToPage(_currentIndex);
        } else {
          // List is ready before first frame: replace with controller with correct initial page.
          final old = _pageController;
          _pageController = PageController(initialPage: _currentIndex);
          old.dispose();
        }
      });
    }
  }

  /// Only the display name is available for safe streaming decrypted entries, and the extension is
  /// used to determine whether it is a HEIF family.
  static bool _isHeifName(String name) {
    final n = name.toLowerCase();
    return n.endsWith('.heic') ||
        n.endsWith('.heif') ||
        n.endsWith('.heix') ||
        n.endsWith('.hevc');
  }

  /// Normalized path, only used for comparison of "whether it is the same file" (not used for
  /// reading and writing).
  static String _normPath(String path) {
    final n = p.normalize(path);
    return Platform.isWindows ? n.toLowerCase() : n;
  }

  /// Deduplicate (by normalized path) and sort by normalized path to ensure that the same file in
  /// the same directory only appears once.
  static List<String> _dedupeSorted(Iterable<String> paths) {
    final seen = <String>{};
    final out = <String>[];
    for (final path in paths) {
      if (seen.add(_normPath(path))) out.add(path);
    }
    out.sort((a, b) => _normPath(a).compareTo(_normPath(b)));
    return out;
  }

  /// Pure function (for isolate to execute): List all image files under [dirPath] (sorted by name),
  /// and make sure [currentPath] is in the result.
  static Future<List<String>> _collectImageSiblings(String dirPath, String currentPath) async {
    final images = <String>[];
    for (final f in Directory(dirPath).listSync()) {
      if (f is File && _looksLikeImage(f.path)) images.add(f.path);
    }
    if (File(currentPath).existsSync()) images.add(currentPath);
    return _dedupeSorted(images);
  }

  /// Main isolate scan (when isolate cannot get up): Use asynchronous `list()` to process each item
  /// one by one. Each item will be given out of the event loop and will not block the UI like
  /// `listSync()`.
  static Future<List<String>> _collectImageSiblingsOnMain(String dirPath, String currentPath) async {
    final images = <String>[];
    try {
      await for (final f in Directory(dirPath).list(followLinks: false)) {
        if (f is File && _looksLikeImage(f.path)) images.add(f.path);
      }
    } catch (_) {
      // Directory is not readable (restricted directory/uninstalled): keep the empty set and leave it to the caller.
    }
    if (File(currentPath).existsSync()) {
      images.add(currentPath);
    }
    return _dedupeSorted(images);
  }

  /// Whether it is an image file: **Look at the extension/MIME first, and only read the first 12
  /// bytes of the file if you cannot tell**.
  ///
  /// The old way of writing puts `_isImageByHeaderSync` at the end of `||`, and `lookupMimeType`
  /// returns **not null and does not start with image/** for known non-image types (`video/mp4`,
  /// `application/zip`...) ⇒ The first condition is false ⇒ Continue to evaluate to the third
  /// condition, so **every non-image file in the directory will be open/read/close once**
  /// (including hundreds of MB) video). A catalog of 2,000 photos adds up to a visible opening
  /// delay.
  static bool _looksLikeImage(String path) {
    final mime = lookupMimeType(path);
    if (mime != null) return mime.startsWith('image/');
    // The magic number is read only when the extension cannot be determined (no extension/ciphertext name).
    if (path.toLowerCase().endsWith('.avif')) return true;
    return _isImageByHeaderSync(path);
  }

  /// Use the file magic number to determine whether it is a common image format and is used for
  /// images without extensions or with encrypted extensions.
  static bool _isImageByHeaderSync(String path) {
    RandomAccessFile? raf;
    try {
      final file = File(path);
      if (!file.existsSync()) return false;
      // ⚠️ Read only the first 12 bytes. Previously, using readAsBytesSync() would read the entire file into memory.
      // If there are hundreds of MB videos in the same level directory (common in encrypted directories), the main thread will be OOM / stuck in an instant.
      // It appears as "black screen when opening picture".
      raf = file.openSync(mode: FileMode.read);
      final bytes = raf.readSync(12);
      if (bytes.length < 12) return false;
      // JPEG
      if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) return true;
      // PNG
      if (bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) return true;
      // GIF
      if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38) return true;
      // BMP
      if (bytes[0] == 0x42 && bytes[1] == 0x4D) return true;
      // WebP (RIFF....WEBP)
      if (bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 &&
          bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50) {
        return true;
      }
      // HEIC/HEIF (ftyp box followed by brand)
      final brand = bytes.sublist(4, 12);
      final brandStr = String.fromCharCodes(brand);
      if (brandStr.contains('heic') || brandStr.contains('heix') || brandStr.contains('mif1')) {
        return true;
      }
      return false;
    } catch (_) {
      return false;
    } finally {
      try {
        raf?.closeSync();
      } catch (_) {}
    }
  }

  void _preloadAdjacent(int index) {
    if (widget.siblingItems != null || widget.siblingAssets != null) {
      _loadAssetFile(index);
      _loadAssetFile(index - 1);
      _loadAssetFile(index + 1);
    }
    // Remote images are downloaded on demand (local paths will be automatically skipped by _loadRemoteFile).
    _loadRemoteFile(index);
    _loadRemoteFile(index - 1);
    _loadRemoteFile(index + 1);
  }

  /// Get the file path (remote or local) corresponding to the specified page index.
  String? _pathAtIndex(int index) {
    if (widget.siblingItems != null &&
        index >= 0 &&
        index < widget.siblingItems!.length) {
      final item = widget.siblingItems![index];
      if (item is FileSystemEntity) return item.path;
    }
    if (_imageList.isNotEmpty && index >= 0 && index < _imageList.length) {
      return _imageList[index];
    }
    return null;
  }

  /// Title of page [index].
  ///
  /// The display name given by the caller is taken first (the encrypted entry is the real file name
  /// after decryption); if not, it falls back to the path basename, and first restores the
  /// streaming URL to the original virtual path - otherwise the title bar will pop up a whole
  /// string of `decrypt.jpg?path=...`.
  String _titleOf(int index) {
    final names = widget.siblingNames;
    if (names != null && index >= 0 && index < names.length) {
      final n = names[index];
      if (n.isNotEmpty) return n;
    }
    final p = _pathAtIndex(index);
    if (p == null) return L10n.of(context).image_fallback_title;
    var raw = p;
    if (raw.startsWith('http://')) {
      try {
        raw = Uri.parse(raw).queryParameters['path'] ?? raw;
      } catch (_) {}
    }
    return raw.split('/').last.split('\\').last;
  }

  /// Remote images are downloaded to the local cache on demand, and the display is refreshed after
  /// completion.
  Future<void> _loadRemoteFile(int index) async {
    final path = _pathAtIndex(index);
    if (path == null || !path.startsWith('remote://')) return;
    if (_remoteCache.containsKey(index) || _remoteLoading.contains(index))
      return;
    _remoteLoading.add(index);
    try {
      final local = await FileManagerProvider.downloadRemoteFileToCache(path);
      if (mounted && local != null) {
        setState(() {
          _remoteCache[index] = File(local);
        });
      }
    } catch (_) {
    } finally {
      _remoteLoading.remove(index);
    }
  }

  Future<void> _loadAssetFile(int index) async {
    final length = widget.siblingItems != null
        ? widget.siblingItems!.length
        : (widget.siblingAssets != null ? widget.siblingAssets!.length : 0);
    if (index < 0 || index >= length) return;
    if (_fileCache.containsKey(index) && _fileCache[index] != null) return;

    if (widget.siblingItems != null) {
      final item = widget.siblingItems![index];
      if (item is AssetEntity) {
        final file = await item.file;
        if (mounted && file != null) {
          setState(() {
            _fileCache[index] = file;
          });
        }
      } else if (item is FileSystemEntity) {
        // The remote path is handled by _loadRemoteFile, where only local files are cached.
        if (!item.path.startsWith('remote://')) {
          setState(() {
            _fileCache[index] = File(item.path);
          });
        }
      }
    } else if (widget.siblingAssets != null) {
      final asset = widget.siblingAssets![index];
      final file = await asset.file;
      if (mounted && file != null) {
        setState(() {
          _fileCache[index] = file;
        });
      }
    }
  }

  /// Switch to immersive viewing: Show and hide the top meta information bar/bottom operation
  /// button, and report "whether to display the navigation bar" to the shell - the bottom 4-tab is
  /// retracted during immersive viewing, and then displayed when the operation button is called up.
  void _toggleShellUI() {
    setState(() {
      _showUI = !_showUI;
    });
    ShellNavigator.setChildImmersive(!_showUI);
  }

  @override
  void dispose() {
    // Be sure to reset the shell immersion state when leaving the viewer, otherwise the bottom bar will remain hidden after returning to the home page.
    ShellNavigator.setChildImmersive(false);
    _pageController.dispose();
    for (final c in _pageScaleStateControllers.values) {
      c.dispose();
    }
    _pageScaleStateControllers.clear();
    super.dispose();
  }

  /// Get the File object of the current picture
  File? _getCurrentFile() {
    // Encryption/streaming scenario: **Page by page** judgment - the current page is the stream address (http://) when there is no local file,
    // Operations that rely on local files are safely downgraded to no-op; however, **plaintext** images mixed in the same directory must still be returned normally.
    // File, otherwise details/share/delete will all become invalid when you turn to the plain text page.
    if (widget.streamUrl != null) {
      final p = _pathAtIndex(_currentIndex);
      if (p == null || p.contains('://')) return null;
      return File(p);
    }

    if (widget.siblingItems != null &&
        _currentIndex < widget.siblingItems!.length) {
      final item = widget.siblingItems![_currentIndex];
      if (item is AssetEntity) {
        return _fileCache[_currentIndex];
      } else if (item is FileSystemEntity) {
        if (item.path.startsWith('remote://'))
          return _remoteCache[_currentIndex];
        return File(item.path);
      }
    } else if (widget.siblingAssets != null &&
        _currentIndex < widget.siblingAssets!.length) {
      return _fileCache[_currentIndex];
    } else if (_imageList.isNotEmpty && _currentIndex < _imageList.length) {
      final fp = _imageList[_currentIndex];
      if (fp.startsWith('remote://')) return _remoteCache[_currentIndex];
      return File(fp);
    }
    return null;
  }

  /// Get the album [AssetEntity] corresponding to the current picture (only the album entry is
  /// available, file system/remote is null).
  AssetEntity? _getCurrentAsset() {
    if (widget.siblingItems != null &&
        _currentIndex < widget.siblingItems!.length) {
      final item = widget.siblingItems![_currentIndex];
      if (item is AssetEntity) return item;
    } else if (widget.siblingAssets != null &&
        _currentIndex < widget.siblingAssets!.length) {
      return widget.siblingAssets![_currentIndex];
    }
    return null;
  }

  String _humanSize(int bytes) {
    const suffixes = ['B', 'KB', 'MB', 'GB'];
    var s = bytes.toDouble();
    var i = 0;
    while (s >= 1024 && i < suffixes.length - 1) {
      s /= 1024;
      i++;
    }
    return '${s.toStringAsFixed(1)} ${suffixes[i]}';
  }

  /// Refresh the size/size/format of the current picture, as well as the EXIF shooting parameter
  /// subline in the upper right corner. Parse the original size of the current page image (required
  /// by height adaptation mode). Only takes effect on local files/cached remote files; SVG
  /// maintains contained adaptation with streaming decryption graph.
  Future<void> _resolveCurrentImageSize() async {
    File? f;
    final path = _pathAtIndex(_currentIndex);
    if (path != null && !path.startsWith('remote://')) {
      f = File(path);
    } else if (_remoteCache[_currentIndex] != null) {
      f = _remoteCache[_currentIndex];
    }
    if (f == null || !f.existsSync()) return;
    // HEIF cannot be handed over to the engine for full frame decoding (SIGABRT in issue #61). The native bridge will pass by
    // Return to the original size. Here you only need a 64px thumbnail to get it, with minimal overhead; if it fails, keep it.
    // "Adapt to width" does not affect viewing.
    if (isHeifFile(f)) {
      try {
        final r = await HeifDecoder.decode(f.path, 64);
        if (r != null && r.width > 0 && r.height > 0 && mounted) {
          setState(() {
            _imageSize = Size(r.width.toDouble(), r.height.toDouble());
          });
        }
      } catch (_) {}
      return;
    }
    try {
      // Prioritize using the file header to parse the size (zero decoding overhead, no repeated decoding of the image being displayed);
      // AVIF and other formats not supported by the image package fall back to the full decoding path of the provider below.
      ImageEditInfo? info;
      try {
        final header = await _readHeaderBytes(f, 1024 * 1024);
        info = await _editService.readInfo(header);
      } catch (_) {
        info = null;
      }
      final resolved = info;
      if (resolved != null && mounted) {
        setState(() {
          _imageSize = Size(resolved.width.toDouble(), resolved.height.toDouble());
        });
        return;
      }
      // This fallback will decode the entire image into memory (for read size only). A few dozen MB of original image is enough to
      // The memory peak value is pushed up a bit, and oversized files are simply skipped: when the size cannot be obtained, press "Adapt to Width" to display.
      // Does not affect viewing.
      try {
        if (await f.length() > 40 * 1024 * 1024) return;
      } catch (_) {}
      // What is required here is the **original** size, which cannot be downsampled; HEIF has used the original bridge to obtain the size separately above.
      // What comes here will only be formats that Skia can solve, and FileImage will not trigger engine abort.
      final provider = f.path.toLowerCase().endsWith('.avif')
          ? FileAvifImage(f) as ImageProvider
          : FileImage(f) as ImageProvider;
      final completer = Completer<ImageInfo>();
      final listener = ImageStreamListener(
        (info, _) {
          if (!completer.isCompleted) completer.complete(info);
        },
        onError: (e, s) {
          if (!completer.isCompleted) completer.completeError(e);
        },
      );
      final stream = provider.resolve(ImageConfiguration.empty);
      stream.addListener(listener);
      try {
        final info = await completer.future
            .timeout(const Duration(seconds: 3));
        if (mounted) {
          setState(() {
            _imageSize =
                Size(info.image.width.toDouble(), info.image.height.toDouble());
          });
        }
        info.dispose();
      } finally {
        stream.removeListener(listener);
      }
    } catch (_) {}
  }

  /// The maximum decoding size (pixels on the long side) when viewed in full screen.
  ///
  /// Why must it be restricted: `FileImage` is **full-size decoding**, `ImageGenerator` of Android
  /// side-running engine (underlying `ImageDecoder` / `BitmapFactory`). A 100 million pixel photo
  /// requires about 400 MB of bitmap. When the allocation fails, Java throws an exception, and the
  /// engine uses `FML_CHECK(fml::jni::CheckException(env))` to assert in
  /// `android_image_generator.cc:117` - if the assertion fails, it is SIGABRT, and Dart has no
  /// chance to catch (issue #60 reports this line). So we can only press down the target size
  /// before decoding, and try/catch can't hold it back afterwards.
  static const int _kMaxDecodeSide = 4096;

  /// Construct a provider for viewing: downsample and decode according to the screen size
  /// (including pixel ratio, up to 2 times), which not only prevents the entire decoding of a very
  /// large image from exploding the memory, but also ensures that there are still enough details
  /// after scaling. AVIF Use flutter_avif's own decoder (exceptions can be caught by Dart), leaving
  /// it as is.
  ///
  /// HEIC/HEIF is transferred from [imageProviderForFile] to native bridge safe decoding: the
  /// engine's AndroidImageGenerator will **ignore** the entire downsampling size here for decoding,
  /// and as soon as the Java side throws an exception, FML_CHECK → SIGABRT (issue #60 / #61),
  /// ResizeImage cannot stop it.
  ImageProvider _viewerProvider(File file, bool isAvif, BuildContext context) {
    if (isAvif) return FileAvifImage(file);
    final size = MediaQuery.sizeOf(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    // More than 2 times the pixel ratio has no benefit to the human eye, it just takes up memory in vain.
    final double want =
        math.max(size.width, size.height) * (dpr > 2.0 ? 2.0 : dpr);
    final int side = want.clamp(720.0, _kMaxDecodeSide.toDouble()).round();
    return imageProviderForFile(file, cacheWidth: side, cacheHeight: side);
  }

  /// The actual pixel size after decoding of the current page bitmap (childSize semantics of
  /// photo_view).
  ///
  /// It must be derived with the same parameters as the decoding upper limit of [_viewerProvider]
  /// (long side = side, proportional preservation), otherwise the contained / original size will be
  /// calculated based on the wrong basis. AVIF Go to [FileAvifImage] Full size decoding, the bitmap
  /// is the original size. If parsing fails, null is returned and the viewer falls back to
  /// contained.
  Size? _decodedChildSize(File? imgFile, bool isAvif, BuildContext context) {
    final original = _imageSize;
    if (imgFile == null ||
        original == null ||
        original.width <= 0 ||
        original.height <= 0) {
      return null;
    }
    if (isAvif) return original;
    final size = MediaQuery.sizeOf(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final double want =
        math.max(size.width, size.height) * (dpr > 2.0 ? 2.0 : dpr);
    final double side = want.clamp(720.0, _kMaxDecodeSide.toDouble());
    final factor =
        math.min(1.0, side / math.max(original.width, original.height));
    return Size(original.width * factor, original.height * factor);
  }

  /// Only the first [length] bytes of the file are read (if insufficient, read all), which is used
  /// for header parsing to avoid reading the entire file.
  static Future<Uint8List> _readHeaderBytes(File file, int length) async {
    final raf = await file.open(mode: FileMode.read);
    try {
      final size = await raf.length();
      final n = size < length ? size : length;
      return await raf.read(n);
    } finally {
      await raf.close();
    }
  }

  Future<void> _refreshMeta() async {
    final file = _getCurrentFile();
    if (file == null || !file.existsSync()) {
      if (mounted) setState(() => _currentDims = null);
      return;
    }
    try {
      // Read-only file header (1MB) to size/format the decoder: previously readAsBytes() would
      // The entire 30MB original image is read into the memory, and the huge amount is allocated instantly when turning the page. Very few write SOF in
      // For malformations after 1MB JPEG, full read fallback is performed.
      Uint8List headerBytes;
      try {
        headerBytes = await _readHeaderBytes(file, 1024 * 1024);
      } catch (_) {
        headerBytes = await file.readAsBytes();
      }
      ImageEditInfo info;
      try {
        info = await _editService.readInfo(headerBytes);
      } catch (_) {
        // Only malformed images that write SOF after 1 MB require retrying the entire file. No more oversized files
        // Full read - it's not worth pulling dozens of MB into memory for one row size/format, just give up refreshing.
        if (await file.length() > 64 * 1024 * 1024) rethrow;
        info = await _editService.readInfo(await file.readAsBytes());
      }
      final size = await file.length();
      // File modification time (shown in the top bar)
      String? modified;
      try {
        final stat = await file.stat();
        modified = stat.modified
            .toString()
            .replaceFirst('.000', '')
            .split('.')
            .first;
      } catch (_) {
        modified = null;
      }
      // Lightweight EXIF reading: take the device/shutter/ISO/aperture text field + GPS coordinates, without doing histogram/network inverse encoding.
      ImageMetadata? exif;
      try {
        final meta = await ImageMetadataService.instance.readExifOnly(file);
        // readExifOnly is never null; when there is no EXIF, hasExif=false, the subline is not displayed.
        exif = meta.hasExif ? meta : null;
      } catch (_) {
        exif = null;
      }
      // Position: Album AssetEntity takes precedence (zero resolution), otherwise falls back to EXIF GPS coordinates.
      double? lat, lng;
      final asset = _getCurrentAsset();
      if (asset != null && asset.latitude != null && asset.longitude != null) {
        lat = asset.latitude;
        lng = asset.longitude;
      }
      if (lat == null && exif != null) {
        lat = exif.latitudeNum;
        lng = exif.longitudeNum;
      }
      String? locText;
      if (lat != null && lng != null) {
        locText =
            '${lat.abs().toStringAsFixed(6)}°${lat >= 0 ? 'N' : 'S'}, ${lng.abs().toStringAsFixed(6)}°${lng >= 0 ? 'E' : 'W'}';
      }
      if (!mounted) return;
      setState(() {
        _currentDims = '${info.width} x ${info.height}';
        _currentFormat = info.format;
        _currentSizeStr = _humanSize(size);
        _currentModified = modified;
        _currentExif = exif;
        _currentLocationText = locText;
        _currentLat = lat;
        _currentLng = lng;
      });
    } catch (_) {
      if (mounted) setState(() => _currentDims = null);
    }
  }

  /// Open the image editor (remote images are downloaded to the cache first).
  Future<void> _openEditor() async {
    final l10n = L10n.of(context);
    var file = _getCurrentFile();
    if (file == null) return;
    String localPath = file.path;
    if (localPath.startsWith('remote://')) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.editor_downloading)));
      final cached = await FileManagerProvider.downloadRemoteFileToCache(
        localPath,
      );
      if (cached == null) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.editor_unsupported),
            backgroundColor: Colors.redAccent,
          ),
        );
        return;
      }
      localPath = cached;
    }
    if (!mounted) return;
    final result = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => ImageEditorScreen(imagePath: localPath),
      ),
    );
    if (result == true && mounted) setState(() {});
  }

  /// Rotate the current image 90 degrees clockwise and save it in place (overwriting the original
  /// file and retaining the PNG/JPEG format). View state rotation: only changes the preview angle,
  /// does not write back the file, and is completed instantly with no prompts.
  void _rotateImage90() {
    setState(() {
      _rotation += math.pi / 2;
    });
  }

  void _showImageOptions() {
    final l10n = L10n.of(context);
    final file = _getCurrentFile();
    final filePath = file?.path;

    showModalBottomSheet(
      context: context,
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        final theme = Theme.of(ctx);
        final primary = theme.colorScheme.primary;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        file?.path.split('/').last.split('\\').last ?? 'Image',
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              if (filePath != null && FileUtils.isArchive(filePath)) ...[
                ListTile(
                  leading: Icon(Broken.archive, color: primary, size: 22),
                  title: Text(l10n.ui_extract),
                  onTap: () {
                    Navigator.pop(ctx);
                    _extractArchive();
                  },
                ),
              ],
              ListTile(
                leading: Icon(Broken.document_copy, color: primary, size: 22),
                title: Text(l10n.ui_copy),
                onTap: () {
                  Navigator.pop(ctx);
                  _copyToClipboard();
                },
              ),
              ListTile(
                leading: Icon(Broken.scissor, color: primary, size: 22),
                title: Text(l10n.ui_cut),
                onTap: () {
                  Navigator.pop(ctx);
                  _cutToClipboard();
                },
              ),
              if (filePath != null) ...[
                ListTile(
                  leading: Icon(Broken.folder_open, color: primary, size: 22),
                  title: Text(l10n.msgcd8264f1),
                  onTap: () {
                    Navigator.pop(ctx);
                    _showInLocation();
                  },
                ),
                ListTile(
                  leading: Icon(Broken.edit, color: primary, size: 22),
                  title: Text(l10n.msgc8ce4b36),
                  onTap: () {
                    Navigator.pop(ctx);
                    _renameFile();
                  },
                ),
                ListTile(
                  leading: Icon(Broken.eye, color: primary, size: 22),
                  title: Text(l10n.msg2a4cfb07),
                  onTap: () {
                    Navigator.pop(ctx);
                    _openWith();
                  },
                ),
              ],
              ListTile(
                leading: Icon(Broken.info_circle, color: primary, size: 22),
                title: Text(l10n.ui_properties),
                onTap: () {
                  Navigator.pop(ctx);
                  _showImageInfo();
                },
              ),
              ListTile(
                leading: const Icon(Icons.share_outlined, size: 22),
                title: Text(l10n.ui_share),
                onTap: () {
                  Navigator.pop(ctx);
                  _shareCurrentImage();
                },
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  void _copyToClipboard() {
    final file = _getCurrentFile();
    if (file == null) return;
    final provider = context.read<FileManagerProvider>();
    provider.setClipboard([file.path], isCut: false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Copied ${p.basename(file.path)} to clipboard')),
    );
  }

  void _cutToClipboard() {
    final file = _getCurrentFile();
    if (file == null) return;
    final provider = context.read<FileManagerProvider>();
    provider.setClipboard([file.path], isCut: true);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Cut ${p.basename(file.path)} to clipboard')),
    );
  }

  void _showInLocation() {
    final currentPath = _pathAtIndex(_currentIndex);
    if (currentPath == null) return;
    final fmProvider = context.read<FileManagerProvider>();
    // Background Browse has correctly loaded the directory and highlighted it (responsible for showFileInLocation / showRemoteFileInLocation),
    // The only thing missing is that the top-level tab on the homepage still stays on the "Category" page. Set navigateToBrowseTab first,
    // From the home page ValueListenableBuilder completes the top-level switching of "switch to browsing tab" after popping back to the home page.
    // Applies to both local and remote paths.
    fmProvider.setNavigateToBrowseTab(true);
    // Bounce back to the homepage at one time (close the image browsing page and possible upper routing), consistent with global search/recent file jump
    Navigator.of(context).popUntil((route) => route.isFirst);
    if (currentPath.startsWith('remote://')) {
      fmProvider.showRemoteFileInLocation(currentPath);
    } else {
      fmProvider.showFileInLocation(currentPath);
    }
  }

  Future<void> _renameFile() async {
    final file = _getCurrentFile();
    if (file == null) return;
    final l10n = L10n.of(context);

    final newName = await FileActionDialogs.showRenameDialog(
      context,
      currentName: p.basename(file.path),
      title: l10n.msgc8ce4b36,
      hint: l10n.msgf139c5cf,
      actionText: l10n.msgc8ce4b36,
    );
    if (newName == null) return;
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return;

    try {
      await context.read<FileManagerProvider>().renameFile(
        file.path,
        trimmed,
        context,
      );
      final newPath = p.join(file.parent.path, trimmed);

      if (widget.siblingItems != null &&
          _currentIndex < widget.siblingItems!.length) {
        final item = widget.siblingItems![_currentIndex];
        if (item is FileSystemEntity) {
          widget.siblingItems![_currentIndex] = File(newPath);
        }
      }
      if (_imageList.isNotEmpty && _currentIndex < _imageList.length) {
        _imageList[_currentIndex] = newPath;
      }

      setState(() {});
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.toString()),
          backgroundColor: Colors.redAccent,
        ),
      );
    }
  }

  void _openWith() {
    final file = _getCurrentFile();
    if (file == null) return;
    context.read<FileManagerProvider>().showOpenWithSheet(context, file.path);
  }

  void _extractArchive() {
    final file = _getCurrentFile();
    if (file == null) return;
    context.read<FileManagerProvider>().extractArchiveDirectly(
      context,
      file.path,
    );
  }

  Future<void> _shareCurrentImage() async {
    final file = _getCurrentFile();
    if (file != null && file.existsSync()) {
      // Unify the FolderShareService: JPEG/PNG and the picture will pop up with the option of "normal sharing/safe sharing"
      await FolderShareService.sharePaths(context, [file.path]);
    }
  }

  Future<void> _deleteCurrentImage() async {
    final l10n = L10n.of(context);
    final file = _getCurrentFile();

    // Check if it is an AssetEntity (album picture)
    AssetEntity? asset;
    if (widget.siblingItems != null &&
        _currentIndex < widget.siblingItems!.length) {
      final item = widget.siblingItems![_currentIndex];
      if (item is AssetEntity) asset = item;
    } else if (widget.siblingAssets != null &&
        _currentIndex < widget.siblingAssets!.length) {
      asset = widget.siblingAssets![_currentIndex];
    }

    if (file == null && asset == null) return;

    final (confirmed, toTrash) = await FileActionDialogs.showDeleteConfirmDialog(
      context,
      content: l10n.msgee14ee27,
      // [_titleOf] of the name reuse title bar: the encrypted entry takes the decrypted real file name.
      // The streaming URL has also been restored to match the interface text the user sees at the moment.
      items: DeleteConfirmItems.from([
        DeleteConfirmItem(
          name: _titleOf(_currentIndex),
          isDirectory: false,
        ),
      ]),
    );

    if (confirmed != true) return;

    try {
      // Determine whether it is a remote path
      final currentPath = _pathAtIndex(_currentIndex);
      final isRemote =
          currentPath != null && currentPath.startsWith('remote://');

      if (asset != null) {
        // Album pictures are deleted through PhotoManager (system album semantics, do not go to the application recycle bin)
        await PhotoManager.editor.deleteWithIds([asset.id]);
      } else if (file != null && file.existsSync()) {
        // Check "Move to Recycle Bin" → Move to application recycle bin; otherwise delete directly
        if (toTrash == true) {
          await RecycleBinService.moveToTrash(file.path);
        } else {
          await file.delete();
        }
      }
      if (!mounted) return;

      // Local deletion: instantly crop the provider list (no need to rescan the entire volume)
      if (!isRemote && currentPath != null) {
        MediaProvider.instance?.pruneDeletedMediaPaths([currentPath]);
      }
      // Remote deletion: synchronously delete the original files in the remote directory + crop the provider list
      if (isRemote && currentPath != null) {
        await FileManagerProvider.deleteRemotePath(currentPath);
        MediaProvider.instance?.pruneDeletedMediaPaths([currentPath]);
      }

      // Remove from list and navigate
      final total =
          widget.siblingItems?.length ??
          widget.siblingAssets?.length ??
          _imageList.length;
      if (_imageList.isNotEmpty && _currentIndex < _imageList.length) {
        _imageList.removeAt(_currentIndex);
      }
      // Synchronously update siblingItems so that deleted files will no longer remain in the list after the category page is returned.
      if (widget.siblingItems != null &&
          _currentIndex < widget.siblingItems!.length) {
        widget.siblingItems!.removeAt(_currentIndex);
      }
      if (total <= 1) {
        Navigator.pop(context);
        return;
      }
      // Adjust index
      final newTotal = total - 1;
      _currentIndex = _currentIndex.clamp(0, newTotal - 1);
      setState(() {});
      // Jump to new current page
      if (_pageController.hasClients) {
        _pageController.jumpToPage(_currentIndex);
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.toString()),
          backgroundColor: Colors.redAccent,
        ),
      );
    }
  }

  void _showImageInfo() async {
    final l10n = L10n.of(context);
    final file = _getCurrentFile();
    if (file == null) return;

    String fileName = file.path.split('/').last.split('\\').last;
    String filePath = file.path;
    String sizeStr = '-';
    String modifiedStr = '-';

    try {
      if (file.existsSync()) {
        final stat = await file.stat();
        const suffixes = ['B', 'KB', 'MB', 'GB'];
        var s = stat.size.toDouble();
        var i = 0;
        while (s >= 1024 && i < suffixes.length - 1) {
          s /= 1024;
          i++;
        }
        sizeStr = '${s.toStringAsFixed(1)} ${suffixes[i]}';
        modifiedStr = stat.modified.toString().split('.').first;
      }
    } catch (_) {}

    if (!mounted) return;

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.ui_properties),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              fileName,
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
            ),
            const SizedBox(height: 12),
            _infoRow(l10n.ui_path, filePath),
            const SizedBox(height: 8),
            _infoRow(l10n.ui_size, sizeStr),
            const SizedBox(height: 8),
            _infoRow(l10n.img_dimensions, _currentDims ?? '-'),
            const SizedBox(height: 8),
            _infoRow(l10n.msg1303e638, modifiedStr),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(l10n.ui_close),
          ),
        ],
      ),
    );
  }

  Widget _infoRow(String label, String value) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '$label: ',
          style: TextStyle(
            fontSize: 13,
            color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
          ),
        ),
        Expanded(child: Text(value, style: const TextStyle(fontSize: 13))),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final int totalCount = widget.siblingItems != null
        ? widget.siblingItems!.length
        : (widget.siblingAssets != null
              ? widget.siblingAssets!.length
              : _imageList.length);
    String currentTitle = L10n.of(context).image_fallback_title;
    if (widget.siblingItems != null &&
        _currentIndex < widget.siblingItems!.length) {
      final item = widget.siblingItems![_currentIndex];
      if (item is AssetEntity) {
        currentTitle = item.title ?? L10n.of(context).image_fallback_title;
      } else if (item is FileSystemEntity) {
        currentTitle = item.path.split('/').last.split('\\').last;
      }
    } else if (widget.siblingAssets != null &&
        _currentIndex < widget.siblingAssets!.length) {
      currentTitle = widget.siblingAssets![_currentIndex].title ?? L10n.of(context).image_fallback_title;
    } else if (_imageList.isNotEmpty && _currentIndex < _imageList.length) {
      currentTitle = _titleOf(_currentIndex);
    }

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
      ),
      child: Scaffold(
        backgroundColor: Colors.black,
        extendBodyBehindAppBar: true,
        appBar: _showUI
            ? AppBar(
                backgroundColor: Colors.black.withValues(alpha: 0.55),
                elevation: 0,
                leading: Padding(
                  padding: const EdgeInsets.all(8.0),
                  child: Container(
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.15),
                      shape: BoxShape.circle,
                    ),
                    child: IconButton(
                      icon: const Icon(
                        Icons.arrow_back_ios_new_rounded,
                        color: Colors.white,
                        size: 18,
                      ),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ),
                ),
                title: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      currentTitle,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 0.3,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${_currentIndex + 1} of $totalCount',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.7),
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
                centerTitle: false,
                titleSpacing: 0,
                actions: [
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: PopupMenuButton<int>(
                      tooltip: L10n.of(context).ui_image_fit_mode,
                      icon: Icon(
                        _fitMode == 1
                            ? Icons.height_rounded
                            : _fitMode == 2
                                ? Icons.crop_original_rounded
                                : Icons.fit_screen_rounded,
                        color: Colors.white,
                      ),
                      color: const Color(0xFF1E1E2E),
                      onSelected: (m) {
                        setState(() => _fitMode = m);
                        PreferencesService.saveImageFitMode(m);
                        // Mode 1 requires "screen height/image height", mode 2 requires real size derivation
                        // childSize; both modes will degenerate into contained when not parsed.
                        if (m == 1 || m == 2) _resolveCurrentImageSize();
                        // The page that the user has pinched is in the zoomed state, and photo_view will be skipped.
                        // Recalculation of scaleBoundaries changes - reset forces a return to the new mode
                        // initialScale (with animation). Unscaled pages are handled by recalculation paths.
                        _pageScaleStateControllers[_currentIndex]?.reset();
                      },
                      itemBuilder: (_) => [
                        PopupMenuItem(
                          value: 0,
                          child: Text(
                            L10n.of(context).ui_image_fit_width,
                            style: TextStyle(
                              color: _fitMode == 0
                                  ? Theme.of(context).colorScheme.primary
                                  : Colors.white,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        PopupMenuItem(
                          value: 1,
                          child: Text(
                            L10n.of(context).ui_image_fit_height,
                            style: TextStyle(
                              color: _fitMode == 1
                                  ? Theme.of(context).colorScheme.primary
                                  : Colors.white,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        PopupMenuItem(
                          value: 2,
                          child: Text(
                            L10n.of(context).ui_image_fit_original,
                            style: TextStyle(
                              color: _fitMode == 2
                                  ? Theme.of(context).colorScheme.primary
                                  : Colors.white,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              )
            : null,
        body: Stack(
          children: [
            Dismissible(
              key: const ValueKey('image_viewer_dismissible'),
              direction: _isZoomed
                  ? DismissDirection.none
                  : DismissDirection.vertical,
              onDismissed: (_) => Navigator.pop(context),
              dismissThresholds: const {
                DismissDirection.down: 0.2,
                DismissDirection.up: 0.2,
              },
              child: GestureDetector(
                onTap: () {
                  _toggleShellUI();
                },
                child: PhotoViewGallery.builder(
                  scrollPhysics: _isZoomed
                      ? const NeverScrollableScrollPhysics()
                      : const BouncingScrollPhysics(),
                  pageController: _pageController,
                  itemCount: totalCount,
                  onPageChanged: (index) {
                    setState(() {
                      _currentIndex = index;
                      _rotation = 0.0; // Switch pictures to reset viewing status rotation
                      _imageSize = null;
                    });
                    if (_fitMode == 1 || _fitMode == 2) {
                      _resolveCurrentImageSize();
                    }
                    _preloadAdjacent(index);
                    _refreshMeta();
                  },
                  scaleStateChangedCallback: (state) {
                    setState(() {
                      _isZoomed = state != PhotoViewScaleState.initial;
                    });
                  },
                  builder: (context, index) {
                    File? imgFile;
                    Uint8List? thumbData;
                    String tagKey = 'img_$index';

                    // Encrypted images: Get the respective streaming decrypted URL rendering by **page index**.
                    // ⚠️ You cannot use widget.streamUrl for the entire paragraph: N pages will render the same page.
                    // Swipe left or right and the screen won't move at all (it looks like a page is turning but it's not).
                    final cryptPath = _pathAtIndex(index);
                    if (cryptPath != null && cryptPath.startsWith('http://')) {
                      // HEIC decrypted by safe streaming cannot be handed over to NetworkImage:
                      // The engine will still go to AndroidImageGenerator → maybe SIGABRT.
                      // First implement the local temporary file, and then perform native security decoding.
                      final bool streamHeif = _isHeifName(_titleOf(index));
                      return PhotoViewGalleryPageOptions.customChild(
                        child: Transform.rotate(
                          angle: _rotation,
                          child: streamHeif
                              ? _HeifStreamImage(
                                  url: cryptPath,
                                  targetSide: _kMaxDecodeSide,
                                )
                              : Image(
                                  image: NetworkImage(cryptPath),
                                  fit: BoxFit.contain,
                                  loadingBuilder: (ctx, child, loading) {
                                    if (loading == null) return child;
                                    return const Center(
                                      child: CircularProgressIndicator(
                                        color: Colors.white70,
                                      ),
                                    );
                                  },
                                ),
                        ),
                        initialScale: PhotoViewComputedScale.contained,
                        minScale: PhotoViewComputedScale.contained,
                        maxScale: PhotoViewComputedScale.covered * 4,
                        // The hero tag must be unique per page: a fixed value will cause all pages to share the same tag.
                        heroAttributes: PhotoViewHeroAttributes(tag: cryptPath),
                        onTapUp: (context, details, controllerValue) {
                          _toggleShellUI();
                        },
                      );
                    }

                    if (widget.siblingItems != null) {
                      final item = widget.siblingItems![index];
                      if (item is AssetEntity) {
                        tagKey = item.id;
                        imgFile = _fileCache[index];
                        thumbData = ThumbnailCache.getCached(item.id);
                      } else if (item is FileSystemEntity) {
                        tagKey = item.path;
                        if (item.path.startsWith('remote://')) {
                          imgFile = _remoteCache[index];
                          if (imgFile == null) _loadRemoteFile(index);
                        } else {
                          imgFile = File(item.path);
                        }
                      }
                    } else if (widget.siblingAssets != null) {
                      final asset = widget.siblingAssets![index];
                      tagKey = asset.id;
                      imgFile = _fileCache[index];
                      thumbData = ThumbnailCache.getCached(asset.id);
                    } else {
                      final path = _imageList[index];
                      tagKey = path;
                      if (path.startsWith('remote://')) {
                        imgFile = _remoteCache[index];
                        if (imgFile == null) _loadRemoteFile(index);
                      } else {
                        imgFile = File(path);
                      }
                    }

                    // Remote image downloading: Display loading instructions to avoid blank spaces.
                    if (imgFile == null &&
                        _pathAtIndex(index)?.startsWith('remote://') == true) {
                      return PhotoViewGalleryPageOptions.customChild(
                        child: const Center(
                          child: CircularProgressIndicator(
                            color: Colors.white70,
                          ),
                        ),
                        heroAttributes: PhotoViewHeroAttributes(tag: tagKey),
                      );
                    }

                    final bool isValidFile =
                        imgFile != null &&
                        imgFile.existsSync() &&
                        imgFile.lengthSync() > 16;
                    final bool isAvif =
                        imgFile != null &&
                        imgFile.path.toLowerCase().endsWith('.avif');
                    final bool isSvg =
                        imgFile != null && FileUtils.isSvg(imgFile.path);

                    if (isSvg) {
                      return PhotoViewGalleryPageOptions.customChild(
                        child: SvgPicture.file(imgFile, fit: BoxFit.contain),
                        initialScale: PhotoViewComputedScale.contained,
                        minScale: PhotoViewComputedScale.contained,
                        maxScale: PhotoViewComputedScale.covered * 4,
                        heroAttributes: PhotoViewHeroAttributes(tag: tagKey),
                      );
                    }

                    final ImageProvider provider = isValidFile
                        ? _viewerProvider(imgFile, isAvif, context)
                        : (thumbData != null
                              ? MemoryImage(thumbData)
                              : MemoryImage(_kTransparentImage));

                    // Display mode: 0=Adapt to width (contained) 1=Adapt to height (screen height/image height) 2=Original size (1.0)
                    //
                    // childSize must pass **actual size after bitmap decoding**: of photo_view
                    // contained / The original size is calculated based on childSize; the old implementation does not pass it.
                    // photo_view returns the viewport size ⇒ contained == 1.0 == "original size",
                    // All three modes are collapsed into "adaptive window" (issue #77 "Cut to original size")
                    // "reaction" root cause). The size is not parsed / the thumbnail is null, fallback
                    // contained (consistent with old behavior).
                    final Size? childSize = isValidFile
                        ? _decodedChildSize(imgFile, isAvif, context)
                        : null;
                    final double? fitScale = _fitMode == 0
                        ? null
                        : (_fitMode == 2
                            ? 1.0
                            : (childSize != null && childSize.height > 0
                                ? MediaQuery.sizeOf(context).height /
                                      childSize.height
                                : null));
                    // The lower limit of mode 2 is relaxed to min(1.0, contained): large images allow pinching to zoom out
                    // Adapt to the window (the old implementation of minScale is locked to 1.0 and cannot be reduced); small images
                    // contained > 1, take 1.0 to avoid "opening is less than the lower limit".
                    // The minScale parameter of photo_view is dynamic (numeric or
                    // PhotoViewComputedScale symbolic constants are acceptable), keep the same type here.
                    final dynamic minScale;
                    if (childSize == null) {
                      minScale = fitScale ?? PhotoViewComputedScale.contained;
                    } else {
                      final viewport = MediaQuery.sizeOf(context);
                      final contained = math.min(
                        viewport.width / childSize.width,
                        viewport.height / childSize.height,
                      );
                      minScale = _fitMode == 2
                          ? math.min(1.0, contained)
                          : contained;
                    }
                    return PhotoViewGalleryPageOptions.customChild(
                      child: Transform.rotate(
                        angle: _rotation,
                        child: Image(image: provider, fit: BoxFit.contain),
                      ),
                      childSize: childSize,
                      initialScale: fitScale ?? PhotoViewComputedScale.contained,
                      minScale: minScale,
                      maxScale: PhotoViewComputedScale.covered * 4,
                      heroAttributes: PhotoViewHeroAttributes(tag: tagKey),
                      scaleStateController: _pageScaleStateControllers
                          .putIfAbsent(index, PhotoViewScaleStateController.new),
                      onTapUp: (context, details, controllerValue) {
                        _toggleShellUI();
                      },
                    );
                  },
                ),
              ),
            ),
            if (_showUI) ...[
              // Top meta bar (EXIF + size/size/format)
              Positioned(left: 0, right: 0, top: 0, child: _buildTopMetaBar()),
              // Bottom action button bar: Share · Rotate · Edit · Delete · More (three dots)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _buildBottomActionBar(),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// EXIF sub-line in the upper right corner: Aperture · Shutter · ISO · Device, automatically
  /// skipped if there is no relevant field.
  String _buildExifSubtitle(ImageMetadata exif) {
    final parts = <String>[];
    if (exif.aperture != null && exif.aperture!.isNotEmpty) {
      // The service returns a form such as "F:2.8", which is uniformly "f/2.8".
      final v = exif.aperture!.startsWith('F:')
          ? exif.aperture!.substring(2)
          : exif.aperture!;
      parts.add('f/$v');
    }
    if (exif.shutter != null && exif.shutter!.isNotEmpty) {
      // service returns a form such as "S:1/100" or "S:2.0s", with the prefix removed and s added.
      final v = exif.shutter!.startsWith('S:')
          ? exif.shutter!.substring(2)
          : exif.shutter!;
      parts.add(v.endsWith('s') ? v : '$v');
    }
    if (exif.iso != null && exif.iso!.isNotEmpty) {
      parts.add('ISO${exif.iso}');
    }
    if (exif.device != null && exif.device!.isNotEmpty) {
      parts.add(exif.device!);
    }
    return parts.join('  ·  ');
  }

  /// Click on the location information and use geo: URI to call up the system map to view the
  /// shooting coordinates (available offline, no API key required).
  Future<void> _openLocationInMap() async {
    final lat = _currentLat;
    final lng = _currentLng;
    if (lat == null || lng == null) return;
    final q = '${lat.toStringAsFixed(6)},${lng.toStringAsFixed(6)}';
    final uri = Uri.parse('geo:$q?q=$q');
    try {
      if (await canLaunchUrl(uri)) await launchUrl(uri);
    } catch (_) {
      // Silently ignored when there is no map app.
    }
  }

  /// Top meta information bar: displays EXIF shooting parameters (if any) + size/size/format.
  Widget _buildTopMetaBar() {
    final l10n = L10n.of(context);
    final dims = _currentDims ?? '…';
    final size = _currentSizeStr ?? '…';
    final fmt = _currentFormat ?? '…';
    final modified = _currentModified ?? '…';
    final exifSubtitle = _currentExif != null
        ? _buildExifSubtitle(_currentExif!)
        : '';
    // The title is only displayed if there is an actual shooting parameter field (aperture/shutter/ISO/device...),
    // Avoid incorrectly displaying the shooting parameter title for pictures with EXIF blocks but no parameter fields.
    final hasExif = exifSubtitle.isNotEmpty;
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.black.withValues(alpha: 0.6), Colors.transparent],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 20),
      child: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Size/size (left, adaptively fills the remaining space) + format/time (right, wrap content, overall right shift).
            // The right column is internally aligned to the left, so that "Format" and "Time" are aligned; the whole is not Expanded, and Expanded on the left is pushed to the right.
            // Avoid squeezing the left size value when the English Dimensions/Format/Time label is too long.
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _infoLine(l10n.img_dimensions, dims),
                      const SizedBox(height: 4),
                      _infoLine(l10n.ui_size, size),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _infoLine(l10n.img_info_format, fmt),
                    const SizedBox(height: 4),
                    _infoLine(l10n.img_info_file_time, modified),
                  ],
                ),
              ],
            ),
            // The bottom of the shooting parameters: if there are any, they will be displayed, if not, they will not be displayed (it will not be abrupt when switching pictures).
            if (hasExif) ...[
              const SizedBox(height: 6),
              _infoLine(l10n.img_info_camera_params, exifSubtitle),
            ],
            // Shooting location (GPS): If there is, it will be displayed. Click to use geo: to call up the map view. If not, it will not be displayed.
            if (_currentLocationText != null) ...[
              const SizedBox(height: 6),
              GestureDetector(
                onTap: _openLocationInMap,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: _infoLine(
                        l10n.img_info_shoot_location,
                        _currentLocationText!,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// A single line of top information bar: label on left, value on right.
  Widget _infoLine(String label, String value) {
    return RichText(
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      text: TextSpan(
        children: [
          TextSpan(
            text: '$label: ',
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.6),
              fontSize: 12,
              fontWeight: FontWeight.w500,
            ),
          ),
          TextSpan(
            text: value,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }

  /// Bottom action button bar: Share · Rotate · Edit · Delete · More (three dots), from left to
  /// right.
  Widget _buildBottomActionBar() {
    final l10n = L10n.of(context);
    final items = <Widget>[
      _ActionBarButton(
        icon: Icons.share_outlined,
        label: l10n.ui_share,
        onTap: _shareCurrentImage,
      ),
      _ActionBarButton(
        icon: Icons.rotate_right_rounded,
        label: l10n.img_rotate,
        onTap: _rotateImage90,
      ),
      _ActionBarButton(
        icon: Broken.edit_2,
        label: l10n.menu_edit_image,
        onTap: _openEditor,
      ),
      _ActionBarButton(
        icon: Broken.trash,
        label: l10n.ui_delete,
        color: Colors.redAccent,
        onTap: _deleteCurrentImage,
      ),
      _ActionBarButton(
        icon: Broken.more,
        label: l10n.ui_more,
        onTap: _showImageOptions,
      ),
    ];
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Colors.black.withValues(alpha: 0.75), Colors.transparent],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(12, 18, 12, 12),
      child: SafeArea(
        top: false,
        child: Row(children: [for (final item in items) Expanded(child: item)]),
      ),
    );
  }
}

/// A single button in the bottom action bar (icon at the top, text at the bottom).
class _ActionBarButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color? color;

  const _ActionBarButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final tint = color ?? Colors.white;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: tint, size: 24),
            const SizedBox(height: 4),
            AutoSizeText(
              label,
              minFontSize: 8,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: tint,
                fontSize: 11,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// HEIC image of safe streaming decryption (same path as issue #61).
///
/// The decrypted stream is `http://127.0.0.1/...`, directly `NetworkImage` will feed HEIF bytes to
/// the engine's AndroidImageGenerator, and an exception thrown by Java decoding will be SIGABRT.
/// Here, first drop the bytes into a temporary file, and then use [HeifImage] for native security
/// decoding; if it fails, only the placeholder icon will be displayed.
class _HeifStreamImage extends StatefulWidget {
  const _HeifStreamImage({required this.url, required this.targetSide});

  final String url;
  final int targetSide;

  @override
  State<_HeifStreamImage> createState() => _HeifStreamImageState();
}

class _HeifStreamImageState extends State<_HeifStreamImage> {
  // Switching back and forth on the same page does not require repeated downloading of the decrypted stream.
  static final Map<String, File> _cache = <String, File>{};

  File? _file;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    final cached = _cache[widget.url];
    if (cached != null && cached.existsSync()) {
      _file = cached;
    } else {
      _fetch();
    }
  }

  @override
  void didUpdateWidget(covariant _HeifStreamImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url == widget.url) return;
    final cached = _cache[widget.url];
    _file = (cached != null && cached.existsSync()) ? cached : null;
    _failed = false;
    if (_file == null) _fetch();
  }

  Future<void> _fetch() async {
    HttpClient? client;
    try {
      client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
      final request = await client.getUrl(Uri.parse(widget.url));
      final response = await request.close();
      final bytes = await consolidateHttpClientResponseBytes(response);
      if (bytes.isEmpty) throw StateError('empty decrypted stream');
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/z3nf113_heif_${widget.url.hashCode}.heic');
      await file.writeAsBytes(bytes, flush: true);
      if (_cache.length >= 8) _cache.clear();
      _cache[widget.url] = file;
      if (mounted) setState(() => _file = file);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      client?.close(force: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final file = _file;
    if (_failed || file == null) {
      return Center(
        child: _failed
            ? const Icon(Icons.broken_image_outlined,
                color: Colors.white54, size: 48)
            : const CircularProgressIndicator(color: Colors.white70),
      );
    }
    return Image(
      image: HeifImage(file, targetSide: widget.targetSide),
      fit: BoxFit.contain,
      errorBuilder: (_, __, ___) => const Center(
        child: Icon(Icons.broken_image_outlined,
            color: Colors.white54, size: 48),
      ),
    );
  }
}
