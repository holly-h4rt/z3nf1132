import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:z3nf113/l10n/generated/app_localizations.dart';

import '../../core/icon_fonts/broken_icons.dart';
import '../../services/quick_transfer_service.dart';
import '../../services/preferences_service.dart';
import '../../providers/file_manager_provider.dart';
import '../screens/internal_file_picker_screen.dart';
import '../widgets/circled_back_button.dart';

/// Quick transfer page: point-to-point direct transfer based on WiFi Direct (P2P), refer to ES
/// quick transfer/QQ face-to-face quick transfer.
///
/// Symmetrical connection model:
/// - Either party can initiate a P2P connection by clicking on the other party's device name; after the P2P connection is established, the Group Owner (GO)
/// Always host TCP ServerSocket and the other party connects as client;
/// - After the connection is successful, the sender/receiver is no longer distinguished: both parties can actively send at any time on the same connection.
/// files, and also receive files from the other party at any time (uniformly scheduled by [TransferSession], a single
/// SocketReader is exclusively occupied by the persistent receiving loop, and the sending response is handed over via internal [_pending]);
/// - Therefore, there is no longer a "send/receive" switch on the page, and the unified display is: device name → nearby device → sending area → receiving area.
class QuickTransferScreen extends StatefulWidget {
  const QuickTransferScreen({super.key});

  @override
  State<QuickTransferScreen> createState() => _QuickTransferScreenState();
}

class _QuickTransferScreenState extends State<QuickTransferScreen>
    with TickerProviderStateMixin {
  final _svc = QuickTransferService();

  bool _busy = false; // Connection in progress (anti-reentrancy)
  bool _scanning = false; // It only means "scanning nearby devices" and is decoupled from _busy. You can still click to connect during scanning.
  String? _deviceName;
  String? _goIp;
  List<PeerDevice> _peers = [];
  PeerDevice? _connectingPeer;
  P2pConnectionState _conn = P2pConnectionState.disconnected;

  // Handshake guard for both parties to connect
  // - _iClickedConnect: Whether the "Connect" button has been clicked on the local UI
  // - _waitingPeerClick: I clicked the connection button, the TCP socket has been created, and I am waiting for the peer to click the connection button.
  // (The waiting page displays "Waiting for the other party to click to connect..." and can be canceled)
  bool _iClickedConnect = false;
  bool _waitingPeerClick = false;

  // Symmetric transmission session established after successful handshake: with Socket + SocketReader,
  // Transmission and reception are uniformly scheduled by the persistent receive loop (see quick_transfer_service.dart for details).
  TransferSession? _session;

  // sender
  List<String> _selectedPaths = [];
  ServerSocket? _server;

  // Receiver path (customizable, persistent)
  String _receiveDir = '/storage/emulated/0/Z3nF113/Receive';

  // schedule
  bool _transferring = false;
  bool _transferStarted = false;
  bool _isSender = false;
  bool _socketReady = false;
  bool _waitingManifest = false;
  int _sent = 0;
  int _total = 0;
  String _currentFile = '';
  bool _done = false;
  String? _error;
  bool _permissionGranted = false;

  StreamSubscription<List<PeerDevice>>? _peersSub;
  StreamSubscription<P2pConnectionState>? _connSub;

  // radar animation
  AnimationController? _radarController;
  AnimationController? _sweepController;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final supported = await _svc.isSupported();
    if (!supported) {
      if (mounted) setState(() => _error = L10n.of(context).quick_transfer_not_supported);
      return;
    }
    _deviceName = await _svc.getDeviceName();
    _receiveDir = PreferencesService.getQuickTransferReceivePath();
    await _checkPermission();
    _peersSub = _svc.peersStream.listen((p) {
      if (mounted) setState(() => _peers = p);
    });
    _connSub = _svc.connectionStream.listen((c) async {
      if (!mounted) return;
      setState(() => _conn = c);
      if (c.connected && c.groupOwnerAddress != null) {
        _goIp = c.groupOwnerAddress;
        // One side of WiFi Direct connect will also pull the other side into the P2P group (system mechanism).
        // So both sides will receive the connected broadcast. In order to achieve "Both parties must be on the UI
        // The experience of "Click to Connect" is only created when the local machine has also clicked on the connection (_iClickedConnect).
        // TCP socket and try a two-way handshake; otherwise, keep the main interface without doing any processing and wait for the user
        // Only when you click the connect button do you enter the subsequent process.
        if (_iClickedConnect && !_transferStarted && !_transferring) {
          _transferStarted = true;
          await _onP2pConnected();
        }
      } else {
        _teardownConnection();
        _waitingPeerClick = false;
      }
    });
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _peersSub?.cancel();
    _connSub?.cancel();
    _server?.close();
    _session?.dispose();
    _svc.disconnect();
    _radarController?.dispose();
    _sweepController?.dispose();
    super.dispose();
  }

  void _ensureRadarControllers() {
    if (_radarController == null) {
      _radarController = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 2400),
      );
      _sweepController = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 1800),
      );
    }
  }

  void _setScanningAnimation(bool scanning) {
    _ensureRadarControllers();
    if (scanning) {
      _radarController?.repeat();
      _sweepController?.repeat();
    } else {
      _radarController?.stop();
      _sweepController?.stop();
    }
  }

  Future<void> _checkPermission() async {
    final ok = await _svc.ensurePermission();
    if (mounted) setState(() => _permissionGranted = ok);
  }

  Future<void> _openSettings() async {
    await _svc.openSettings();
    // Check again after returning from settings
    await _checkPermission();
  }

  Future<void> _startDiscovery() async {
    if (!_permissionGranted) {
      await _checkPermission();
      if (!_permissionGranted) return;
    }
    setState(() => _scanning = true);
    _setScanningAnimation(true);
    final ok = await _svc.startDiscovery();
    if (!ok && mounted) {
      setState(() => _scanning = false);
      _setScanningAnimation(false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(L10n.of(context).quick_transfer_permission_required)),
      );
      return;
    }
    // After discoverPeers is successful, the system will continue to scan for a period of time and keep the radar animation for about 12 seconds.
    // Devices discovered during this period will be displayed in the list in real time.
    await Future.delayed(const Duration(seconds: 12));
    if (mounted) {
      setState(() => _scanning = false);
      _setScanningAnimation(false);
    }
  }

  Future<void> _pickFiles() async {
    final picked = await InternalFilePickerScreen.show(
      context,
      rootPath: '/storage/emulated/0',
      pickDirectory: false,
    );
    if (picked != null && picked.isNotEmpty) {
      setState(() => _selectedPaths = picked);
    }
  }

  Future<void> _pickReceiveDir() async {
    final picked = await InternalFilePickerScreen.show(
      context,
      rootPath: '/storage/emulated/0',
      pickDirectory: true,
    );
    if (picked != null && picked.isNotEmpty) {
      final dir = picked.first;
      setState(() => _receiveDir = dir);
      await PreferencesService.saveQuickTransferReceivePath(dir);
    }
  }

  /// The user clicks the "Connect" button: Mark the machine as connected and check whether the two paths have been connected according to P2P.
  /// - P2P Not connected (this machine is the party that clicked first): Execute native connect to pull in the group, and then the
  /// connectionStream listens to connected and then builds socket + handshake;
  /// - P2P is connected (indicating that the other party has already been added to my group on the native layer, but I just clicked on it on the UI):
  /// Skip the native connect and directly create a socket + two-way handshake to proceed to the next step.
  Future<void> _connectPeer(PeerDevice peer) async {
    // Prevent duplicate clicks
    if (_busy || _transferStarted || _transferring) return;
    setState(() {
      _iClickedConnect = true;
      _busy = true;
      _connectingPeer = peer;
      _error = null;
      _transferStarted = false;
    });

    // Situation A: The P2P group has been established (the other party clicked the connection first, and I was pulled into the group on the native layer),
    // Here we directly follow the socket establishment + two-way handshake process, without having to adjust the native connect.
    if (_conn.connected && _goIp != null && !_transferStarted) {
      _transferStarted = true;
      await _onP2pConnected();
      return;
    }

    // Situation B: P2P is not connected. As the first party, I initiate a native connect.
    // The device only comes from the current "Nearby Devices" scan results; the old version saves the device name and then reconnects by name.
    // It still needs to be rescanned, and occasionally it still fails to connect. Now, the device currently scanned will be used.
    _setScanningAnimation(true);
    try {
      // First clean up any old groups that may exist and ensure that a new group is created to avoid "already connected" causing connect failure.
      try {
        await _svc.disconnect();
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 300));
      await _svc.connect(peer.address);
      // The successful connection is driven by connectionStream, there is no need to wait here
    } catch (e) {
      _setScanningAnimation(false);
      if (mounted) {
        final message = _formatConnectError(e, context);
        setState(() {
          _error = message;
          _busy = false;
          _connectingPeer = null;
          _iClickedConnect = false;
        });
      }
    }
  }

  /// Convert native P2P connection exceptions into user-friendly localized prompts to avoid
  /// directly displaying underlying information such as PlatformException(CONNECT_FAILED, reason=0,
  /// null, null).
  String _formatConnectError(Object e, BuildContext context) {
    if (e is PlatformException) {
      final code = e.code;
      if (code == 'CONNECT_FAILED' || code == 'P2P_CONNECT_FAILED' || code == 'connect_failed') {
        return L10n.of(context).quick_transfer_peer_unreachable;
      }
    }
    return e.toString();
  }

  /// After the connection is established (both parties will trigger): Create TCP socket + perform a two-way peer_ready handshake.
  /// During the handshake process, the "Waiting for the other party to click to connect..." waiting page is displayed (cancelable).
  /// The handshake is successful (both parties clicked the connection), and then distributed according to the mode:
  /// - Receiving mode: Enter receiving waiting (waiting for the manifest dialog)
  /// - Send mode: Stay on the main interface and wait for the user to click "Send"
  Future<void> _onP2pConnected() async {
    final goIp = _goIp;
    if (goIp == null) {
      if (mounted) setState(() => _error = L10n.of(context).quick_transfer_create_group_failed);
      return;
    }
    final isGO = _conn.isGroupOwner;
    try {
      // Display waiting page: wait for the other party to click to connect
      if (mounted) {
        setState(() {
          _waitingPeerClick = true;
          _busy = false;
        });
      }

      Socket socket;
      if (isGO) {
        _server = await ServerSocket.bind(InternetAddress.anyIPv4, QuickTransferService.transferPort);
        socket = await _server!.first;
      } else {
        socket = await _connectWithRetry(goIp);
      }

      // Bidirectional peer_ready handshake: only confirms that both parties are online, no more exchange of transceiver roles
      final reader = await _svc.doPeerReadyHandshake(
        socket: socket,
        shouldCancel: () async => !mounted,
      );
      if (!mounted) {
        reader.close();
        socket.destroy();
        return;
      }

      // Establish a symmetric transmission session: both parties can send and receive at any time
      _session = TransferSession(
        socket: socket,
        reader: reader,
        service: _svc,
        saveDir: _receiveDir,
        shouldCancel: () async => !mounted,
        onIncomingManifest: (manifest) async {
          if (mounted) {
            setState(() {
              _isSender = false;
              _transferring = true;
              _waitingManifest = false;
              _error = null;
            });
          }
          return _askAccept(manifest);
        },
        onReceiveProgress: (r, t, cur) {
          if (mounted) {
            setState(() {
              _isSender = false;
              _sent = r;
              _total = t;
              _currentFile = cur;
            });
          }
        },
        onFileSaved: (_) {},
        onReceiveFinished: (success) async {
          if (!mounted) return;
          setState(() {
            _transferring = false;
            _done = success;
            _sent = 0;
            _total = 0;
            _currentFile = '';
          });
          if (success) {
            final open = await _askOpenLocation();
            if (open == true && mounted) {
              // Reuse HomeScreen's pendingBrowseNavigation mechanism to jump to the browsing page and open the receiving directory.
              // Use popUntil(isFirst) to pop back to the homepage (HomeScreen) at once to ensure that no matter whether the fast transfer is from the drawer
              // Or enter from the "Category Page → Toolbox". After popping up, the top level of the home page will be visible and the pending navigation will be consumed;
              // If there is only one layer of pop(), the ToolboxScreen will remain blocking the loaded directory when entering from the toolbox.
              final fileManager = context.read<FileManagerProvider>();
              fileManager.setPendingBrowseNavigation(_receiveDir, []);
              Navigator.of(context).popUntil((route) => route.isFirst);
            }
          }
        },
        onError: (e) {
          if (mounted) setState(() => _error = e.toString());
        },
      );

      setState(() {
        _socketReady = true;
        _waitingPeerClick = false;
      });

      // Start a persistent receive loop (without blocking the UI); the connection is disconnected and the loop ends naturally, and the session is maintained
      // Until the local end is disconnected/reset, thus supporting multiple exchanges within one connection.
      unawaited(_session!.run());
    } on SocketException catch (e) {
      if (mounted) {
        setState(() {
          _error = '${L10n.of(context).quick_transfer_create_group_failed} ($e)';
          _waitingPeerClick = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _waitingPeerClick = false;
        });
      }
    }
  }

  /// Sender manual trigger: Push manifest + file stream on the same connection over a symmetric
  /// session. The connection remains uninterrupted and supports multiple exchanges within one
  /// connection.
  Future<void> _startSend() async {
    final session = _session;
    if (session == null || _selectedPaths.isEmpty || _transferring) return;
    if (mounted) {
      setState(() {
        _isSender = true;
        _transferring = true;
        _busy = false;
        _error = null;
        _done = false;
      });
    }
    try {
      final files = await _svc.collectFiles(_selectedPaths);
      if (files.isEmpty) {
        if (mounted) setState(() => _transferring = false);
        return;
      }
      if (mounted) {
        setState(() {
          _total = files.fold(0, (s, f) => s + f.size);
          _sent = 0;
        });
      }
      await session.sendFiles(
        files: files,
        onProgress: (s, t, cur) {
          if (mounted) {
            setState(() {
              _sent = s;
              _total = t;
              _currentFile = cur;
              _isSender = true;
            });
          }
        },
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(L10n.of(context).quick_transfer_complete)),
        );
        setState(() {
          _transferring = false;
          _done = true;
        });
      }
    } on SocketException catch (e) {
      if (mounted) {
        setState(() => _error = '${L10n.of(context).quick_transfer_create_group_failed} ($e)');
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _transferring = false);
    }
  }

  /// The non-GO end connects to GO as a client, with retries to deal with the timing window when GO
  /// has not completed the bind.
  Future<Socket> _connectWithRetry(String goIp) async {
    Socket? socket;
    for (int i = 0; i < 25; i++) {
      try {
        socket = await Socket.connect(
          goIp,
          QuickTransferService.transferPort,
          timeout: const Duration(seconds: 2),
        );
        break;
      } catch (_) {
        await Future.delayed(const Duration(milliseconds: 200));
        if (!mounted) rethrow;
      }
    }
    if (socket == null) throw Exception(L10n.of(context).quick_transfer_create_group_failed);
    return socket;
  }

  /// Clean up TCP connection and session resources (the P2P group is not moved, it is up to the
  /// caller to decide whether to disconnect)
  void _teardownConnection() {
    _session?.dispose();
    _session = null;
    try {
      _server?.close();
    } catch (_) {}
    _server = null;
    _socketReady = false;
    _transferStarted = false;
    _waitingPeerClick = false;
  }

  void _reset() {
    try {
      _svc.disconnect();
    } catch (_) {}
    _teardownConnection();
    setState(() {
      _conn = P2pConnectionState.disconnected;
      _transferring = false;
      _done = false;
      _error = null;
      _isSender = false;
      _waitingManifest = false;
      _waitingPeerClick = false;
      _iClickedConnect = false;
      _sent = 0;
      _total = 0;
      _currentFile = '';
      _selectedPaths = [];
      _connectingPeer = null;
      _goIp = null;
    });
  }

  Future<bool> _askAccept(Manifest manifest) async {
    final sizeStr = _formatSize(manifest.totalBytes);
    final res = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 24),
        title: Text(L10n.of(ctx).quick_transfer_incoming(_connectingPeer?.name ?? '')),
        content: Text(L10n.of(ctx).quick_transfer_incoming_files(
            manifest.totalCount.toString(), sizeStr)),
        actions: [
          // Reject to the left, receive to the right, and spread the distance between the two ends to reduce the probability of false touches.
          SizedBox(
            width: double.infinity,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: Text(L10n.of(ctx).quick_transfer_reject),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(ctx).pop(true),
                  child: Text(L10n.of(ctx).quick_transfer_accept),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    return res == true;
  }

  Future<bool> _askOpenLocation() async {
    final res = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 24),
        title: Text(L10n.of(ctx).quick_transfer_receive_complete),
        content: Text(L10n.of(ctx).quick_transfer_files_saved_to(_receiveDir)),
        actions: [
          Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text(L10n.of(ctx).quick_transfer_back),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text(L10n.of(ctx).quick_transfer_open_location),
              ),
            ],
          ),
        ],
      ),
    );
    return res == true;
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: const CircledBackButton(),
        title: Text(L10n.of(context).quick_transfer),
        actions: [
          // Disconnection is not allowed while the transmission is in progress; disconnection is allowed during the waiting phase of waiting for the other party to click/receive (the list has not been received).
          if (_conn.connected &&
              (!_transferring || _waitingManifest || _waitingPeerClick))
            TextButton.icon(
              onPressed: () async {
                await _svc.disconnect();
                if (mounted) _reset();
              },
              icon: const Icon(Broken.close_circle),
              label: Text(L10n.of(context).quick_transfer_disconnect),
            ),
        ],
      ),
      body: !_permissionGranted
          ? _buildPermissionPanel(context)
          : _error != null
              ? _buildErrorPanel(context)
              : _waitingPeerClick
                  ? _buildWaitingPeerClick(context)
                  : _transferring
                      ? _buildProgress(context)
                      : _buildMain(context),
    );
  }

  Widget _buildPermissionPanel(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Broken.shield_tick, size: 64, color: Theme.of(context).colorScheme.primary),
            const SizedBox(height: 16),
            Text(L10n.of(context).quick_transfer_permission_required, textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              L10n.of(context).quick_transfer_permission_why,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: _busy ? null : _checkPermission,
              icon: const Icon(Broken.tick_circle),
              label: Text(L10n.of(context).quick_transfer_permission_grant),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _busy ? null : _openSettings,
              icon: const Icon(Broken.setting),
              label: Text(L10n.of(context).quick_transfer_open_settings),
            ),
          ],
        ),
      ),
    );
  }

  /// Wait for the other party to click "Connect" on the UI page (the intermediate state before the
  /// handshake between the two parties)
  Widget _buildWaitingPeerClick(BuildContext context) {
    final theme = Theme.of(context);
    final peerName = _connectingPeer?.name ?? '';
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 88,
              height: 88,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: theme.colorScheme.primaryContainer.withAlpha(100),
              ),
              child: const Center(
                child: SizedBox(
                  width: 40,
                  height: 40,
                  child: CircularProgressIndicator(strokeWidth: 3),
                ),
              ),
            ),
            const SizedBox(height: 24),
            Text(
              peerName.isEmpty
                  ? L10n.of(context).quick_transfer_waiting_peer
                  : L10n.of(context).quick_transfer_waiting_for_x(peerName),
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              L10n.of(context).quick_transfer_ask_peer_connect,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 24),
            OutlinedButton.icon(
              onPressed: _reset,
              icon: const Icon(Broken.close_circle),
              label: Text(L10n.of(context).quick_transfer_cancel),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorPanel(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Broken.info_circle, size: 64, color: Theme.of(context).colorScheme.error),
            const SizedBox(height: 16),
            Text(_error ?? '', textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: () {
                if (_error == L10n.of(context).quick_transfer_permission_required ||
                    _error == L10n.of(context).quick_transfer_create_group_failed) {
                  _checkPermission();
                } else {
                  setState(() => _error = null);
                }
              },
              icon: const Icon(Broken.refresh),
              label: Text(_error == L10n.of(context).quick_transfer_peer_unreachable
                  ? L10n.of(context).ui_close
                  : L10n.of(context).quick_transfer_retry),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMain(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 20),
      children: [
        // 1. Local device card
        _sectionCard(
          colorScheme,
          Row(
            children: [
              _iconBadge(context, Broken.profile_2user),
              const SizedBox(width: 12),
              Expanded(
                child: _deviceNameColumn(context),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        // 2. Nearby device discovery area card (located above the sending area to facilitate discovering the peer before sending)
        _sectionCard(
          colorScheme,
          _buildDiscoveryArea(context),
        ),
        const SizedBox(height: 8),
        // 3. Send area card
        _sectionCard(
          colorScheme,
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _sectionTitle(context, Broken.export,
                  L10n.of(context).quick_transfer_send_mode),
              const SizedBox(height: 8),
              _buildSendBox(context),
            ],
          ),
        ),
        const SizedBox(height: 8),
        // 4. Receiving area cards
        _sectionCard(
          colorScheme,
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _sectionTitle(context, Broken.import,
                  L10n.of(context).quick_transfer_receive_mode),
              const SizedBox(height: 8),
              _buildReceiveBox(context),
            ],
          ),
        ),
      ],
    );
  }

  /// Partition card container: unified with rounded corners and light-colored bottom, it is the
  /// basic visual unit of the main page of Kuaichuan.
  Widget _sectionCard(ColorScheme colorScheme, Widget child) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
      ),
      child: child,
    );
  }

  /// Section title: small icon + weighted title.
  Widget _sectionTitle(BuildContext context, IconData icon, String text) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Icon(icon, size: 18, color: theme.colorScheme.primary),
        const SizedBox(width: 8),
        Text(
          text,
          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
        ),
      ],
    );
  }

  /// Round icon badge: light primary color background + primary color icon, used at the beginning
  /// of the device/partition line.
  Widget _iconBadge(BuildContext context, IconData icon) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: colorScheme.primaryContainer.withAlpha(140),
      ),
      child: Icon(icon, size: 20, color: colorScheme.primary),
    );
  }

  /// The local device name (two lines in the card: label + device name).
  Widget _deviceNameColumn(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          L10n.of(context).quick_transfer_device_name,
          style: theme.textTheme.labelMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          _deviceName ?? '-',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyLarge
              ?.copyWith(fontWeight: FontWeight.w600),
        ),
      ],
    );
  }

  /// Send area: File browsing box (click to select files/folders) + Display the connection status
  /// card and "Send" button after being connected. It is always on the same screen as the receiving
  /// area. After the connection is successful, both parties can actively send without
  /// distinguishing roles.
  Widget _buildSendBox(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final hasSelection = _selectedPaths.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Rounded rectangle: the title/options occupy the left side, and the folder icon is on the right (filled background color).
        // There is no fixed height, and the path text is automatically wrapped to avoid the path being truncated by ellipses on low DPI devices.
        InkWell(
          onTap: _busy ? null : _pickFiles,
          borderRadius: BorderRadius.circular(12),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              color: colorScheme.surfaceContainerHighest.withAlpha(110),
              border: Border.all(
                color: colorScheme.outlineVariant.withAlpha(80),
                width: 1,
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: hasSelection
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              L10n.of(context).quick_transfer_selected_count(_selectedPaths.length),
                              style: theme.textTheme.labelSmall?.copyWith(
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              _selectedPaths.join(' · '),
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                    fontWeight: FontWeight.w500,
                                  ),
                            ),
                          ],
                        )
                      : Text(
                          L10n.of(context).quick_transfer_select_files,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w500,
                              ),
                        ),
                ),
                const SizedBox(width: 8),
                Icon(Broken.folder, size: 20, color: colorScheme.primary),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        // Connected: Display the connection status card + "Send" button (the sender starts the transmission manually,
        // Disabled when no file is selected; fully supported when connecting first and then selecting files)
        if (_conn.connected && _socketReady && !_transferring) ...[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              color: colorScheme.primaryContainer.withAlpha(90),
            ),
            child: Row(
              children: [
                Icon(Broken.tick_circle, size: 20, color: colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _connectingPeer?.name ??
                        L10n.of(context).quick_transfer_connected_btn,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _selectedPaths.isEmpty ? null : _startSend,
              icon: const Icon(Broken.export),
              label: Text(L10n.of(context).quick_transfer_send_button),
            ),
          ),
        ],
      ],
    );
  }

  /// Receiving area: Default receiving path browsing box (click to change the path and make it
  /// persistent). Rounded rectangle, no fixed height, long paths automatically wrapped to avoid
  /// truncation on low DPI devices.
  Widget _buildReceiveBox(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return InkWell(
      onTap: _busy ? null : _pickReceiveDir,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          color: colorScheme.surfaceContainerHighest.withAlpha(110),
          border: Border.all(
            color: colorScheme.outlineVariant.withAlpha(80),
            width: 1,
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    L10n.of(context).quick_transfer_receive_path,
                    style: theme.textTheme.labelSmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _receiveDir,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w500,
                        ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Icon(Broken.folder, size: 20, color: colorScheme.primary),
          ],
        ),
      ),
    );
  }

  Widget _buildDiscoveryArea(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildDiscoveryRow(context),
        const SizedBox(height: 8),
        if (_scanning) ...[
          _RadarScanner(
            radarController: _radarController,
            sweepController: _sweepController,
          ),
          const SizedBox(height: 8),
          Center(
            child: Text(
              L10n.of(context).quick_transfer_scanning,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
          ),
          const SizedBox(height: 8),
        ],
        if (!_scanning)
          Text(
            L10n.of(context).quick_transfer_tap_to_connect,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        if (!_scanning) const SizedBox(height: 8),
        _buildPeerList(context),
      ],
    );
  }

  Widget _buildDiscoveryRow(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      child: FilledButton.tonalIcon(
        onPressed: _scanning ? null : _startDiscovery,
        icon: _scanning
            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Broken.discover),
        label: Text(L10n.of(context).quick_transfer_nearby_devices),
      ),
    );
  }

  Widget _buildPeerList(BuildContext context) {
    // Only the devices currently scanned by "Nearby Devices" are displayed; the old persistent remembered devices have been removed.
    final livePeers = _peers;
    if (livePeers.isEmpty) {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (int i = 0; i < livePeers.length; i++) ...[
          if (i > 0) const SizedBox(height: 8),
          _deviceRowCard(
            context,
            peer: livePeers[i],
            onTap: (_scanning || _conn.connected)
                ? null
                : () => _connectPeer(livePeers[i]),
          ),
        ],
      ],
    );
  }

  /// Equipment row card: shallow bottom row with rounded corners, icon badge + name/address on the
  /// left, connection button on the right fixed to the right edge. The entire left side can be
  /// clicked to initiate a connection.
  Widget _deviceRowCard(
    BuildContext context, {
    required PeerDevice peer,
    required VoidCallback? onTap,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest.withAlpha(90),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // Left side: icon badge + name + address, the entire piece can be clicked to initiate a connection
          Expanded(
            child: InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 10),
                child: Row(
                  children: [
                    _iconBadge(context, Broken.profile_circle),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            peer.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyLarge
                                ?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            peer.address,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          // Right side: connection button, fixed to the right edge
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: _buildConnectButton(context, peer),
          ),
        ],
      ),
    );
  }

  /// The connection button on the right side of the device row: "Connect" is displayed when not
  /// connected, a progress circle is displayed when connected, and "Connected" is displayed when
  /// the connection is successful. This button is displayed in both send/receive modes.
  Widget _buildConnectButton(BuildContext context, PeerDevice p) {
    final isThisConnecting = _connectingPeer?.address == p.address && _busy;
    final isConnected = _conn.connected && _connectingPeer?.address == p.address;
    if (isThisConnecting) {
      return const SizedBox(
        width: 16,
        height: 16,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }
    if (isConnected) {
      return FilledButton.tonal(
        onPressed: null,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Broken.tick_circle, size: 16),
            const SizedBox(width: 4),
            Text(L10n.of(context).quick_transfer_connected_btn),
          ],
        ),
      );
    }
    return FilledButton.tonal(
      onPressed: _busy ? null : () => _connectPeer(p),
      child: Text(L10n.of(context).quick_transfer_connect_btn),
    );
  }

  Widget _buildProgress(BuildContext context) {
    final ratio = _total > 0 ? _sent / _total : 0.0;
    // The receiver is connected but has not yet received the file list from the sender: "Connected" + waiting to be sent is displayed
    // Prompt (indefinite progress bar). The copy must be clear with the waiting page of "waiting for the other party to click to connect"
    // Separate, otherwise the user will mistakenly think that the handshake is not complete.
    final waiting = !_isSender && _waitingManifest && !_done;
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          // Icon badge: green check when waiting for list (the connection has been established, the file is waiting),
          // Otherwise an arrow icon is displayed in the send/receive direction.
          Container(
            width: 88,
            height: 88,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: colorScheme.primaryContainer.withAlpha(100),
            ),
            child: Icon(
              waiting
                  ? Broken.tick_circle
                  : (_isSender ? Broken.export : Broken.import),
              size: 40,
              color: waiting ? Colors.green : colorScheme.primary,
            ),
          ),
          const SizedBox(height: 16),
          Text(
            waiting
                ? L10n.of(context).quick_transfer_connected_waiting_files
                : (_isSender
                    ? L10n.of(context).quick_transfer_sending
                    : L10n.of(context).quick_transfer_receiving),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 16),
          if (waiting)
            const LinearProgressIndicator(minHeight: 6)
          else ...[
            LinearProgressIndicator(value: ratio),
            const SizedBox(height: 8),
            Text('${(ratio * 100).toStringAsFixed(0)}%  ·  ${_formatSize(_sent)} / ${_formatSize(_total)}'),
            const SizedBox(height: 8),
            Text(_currentFile, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall),
          ],
          if (_done) ...[
            const SizedBox(height: 16),
            const Icon(Broken.tick_circle, color: Colors.green, size: 40),
            Text(L10n.of(context).quick_transfer_complete),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _reset,
              icon: const Icon(Broken.arrow_left_2),
              label: Text(L10n.of(context).quick_transfer_back),
            ),
          ],
        ],
      ),
    );
  }
}

/// Radar scan animation: concentric spread + rotating scan sector + center device icon.
class _RadarScanner extends StatelessWidget {
  final AnimationController? radarController;
  final AnimationController? sweepController;

  const _RadarScanner({this.radarController, this.sweepController});

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    return SizedBox(
      height: 180,
      width: double.infinity,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // concentric circle diffusion
          if (radarController != null)
            ...List.generate(3, (i) {
              return AnimatedBuilder(
                animation: radarController!,
                builder: (context, child) {
                  final t = ((radarController!.value + i / 3) % 1.0);
                  final size = 50.0 + t * 130.0;
                  return Container(
                    width: size,
                    height: size,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: color.withAlpha((255 * (1 - t) * 0.55).round()),
                        width: 1.2,
                      ),
                    ),
                  );
                },
              );
            }),
          // Scan sectors
          if (sweepController != null)
            AnimatedBuilder(
              animation: sweepController!,
              builder: (context, child) {
                return Transform.rotate(
                  angle: sweepController!.value * 2 * pi,
                  child: CustomPaint(
                    size: const Size(160, 160),
                    painter: _RadarSweepPainter(color: color),
                  ),
                );
              },
            ),
          // Center equipment icon
          Container(
            width: 56,
            height: 48,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Theme.of(context).colorScheme.primaryContainer,
            ),
            child: Icon(
              Broken.mobile,
              size: 28,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _RadarSweepPainter extends CustomPainter {
  final Color color;

  _RadarSweepPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2;
    final rect = Rect.fromCircle(center: center, radius: radius);
    final paint = Paint()
      ..shader = SweepGradient(
        colors: [
          color.withAlpha(0),
          color.withAlpha(0),
          color.withAlpha((255 * 0.45).round()),
          color.withAlpha(0),
        ],
        stops: const [0.0, 0.55, 0.85, 1.0],
      ).createShader(rect);
    canvas.drawCircle(center, radius, paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
