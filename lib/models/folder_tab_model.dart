import 'file_item_model.dart';
import '../services/remote/remote_client.dart';
import '../models/network_connection_model.dart';

class FolderTab {
  final String id;
  String currentPath;
  List<FileItemModel> currentFiles;

  /// Whether this tab's contents have been enumerated at least once.
  ///
  /// A tab can be restored from SharedPreferences ("remember last opened folder"); in that case
  /// [currentFiles] is an empty constant list, but the directory has never been enumerated — which is different from "this is an empty directory".
  /// A restored tab uses this flag to decide whether to run `loadDirectory` once more:
  /// without it, switching to the tab shows a blank page and requires a manual pull-to-refresh to get content.
  /// Set by the [FileManagerProvider.loadDirectory] entry point (not assigned here),
  /// so any load path (switch / create / forward-back / manual refresh) sets it automatically.
  /// **Not persisted**: after a restart every restored tab is false, which is exactly the scenario that needs it.
  bool hasLoaded;
  bool isLoading;
  bool isRestrictedMode;
  bool needsPermission;
  bool useRootMode;
  bool useShizukuMode;
  bool isRootAvailable;
  final Set<String> selectedPaths;
  double scrollOffset;
  final Map<String, double> scrollPositions;
  bool isPinned;

  // ── Remote connection state ──
  bool isRemote;
  RemoteClient? remoteClient;
  NetworkConnectionModel? remoteConnection;

  // ── Remote encrypted directory (cryptremote://, client-side decryption, read-write) ──
  bool isCryptRemote;

  /// Whether the current path is an in-archive browse view (a `zip://{zip absolute path}|{inner directory}` virtual path).
  ///
  /// In-archive browsing reuses FolderTab's currentPath/currentFiles/pathHistory,
  /// adding no persistence fields: it is identified by the currentPath prefix, and a zip:// path restored after a restart
  /// is re-parsed by the provider's zip branch, requiring no extra state.
  bool get isZipView => currentPath.startsWith('zip://');

  // ── Per-tab navigation history ──
  final List<String> pathHistory;
  int historyIndex;

  FolderTab({
    required this.id,
    required this.currentPath,
    this.currentFiles = const [],
    this.hasLoaded = false,
    this.isLoading = false,
    this.isRestrictedMode = false,
    this.needsPermission = false,
    this.useRootMode = false,
    this.useShizukuMode = false,
    this.isRootAvailable = false,
    Set<String>? selectedPaths,
    this.scrollOffset = 0.0,
    Map<String, double>? scrollPositions,
    this.isPinned = false,
    this.isRemote = false,
    this.remoteClient,
    this.remoteConnection,
    this.isCryptRemote = false,
    List<String>? pathHistory,
    this.historyIndex = -1,
  })  : selectedPaths = selectedPaths ?? {},
        scrollPositions = scrollPositions ?? {},
        pathHistory = pathHistory ?? [];
}
