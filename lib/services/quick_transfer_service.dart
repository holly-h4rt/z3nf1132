import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

/// Fast transmission: WiFi Direct (P2P) control + Socket direct transmission protocol
///
/// Native Kotlin [QuickTransferP2pPlugin] is responsible for P2P discovery/connection/GO IP; This
/// class is responsible for: MethodChannel calling, event streaming, and TCP Socket file/folder
/// direct transfer after successful connection.
///
/// Transport protocol (port [transferPort] = 8989):
/// All non-data frame formats: [4-byte big-endian length][UTF-8 JSON header]
/// JSON Header type value:
/// manifest - file list {totalBytes,totalCount,files:[{relativePath,size,mtime}]}
/// file_start - Single file start {relativePath,size} (receiver reads size bytes of raw data accordingly)
/// file_end - Single file end {relativePath}
/// accept - the recipient accepts
/// reject - the receiver rejects
/// done - all done {cancelled:bool}
/// File data: raw byte stream after file_start and before file_end (without JSON header),
/// Length = file_start.size, sent in chunks.
class QuickTransferService {
  static const String _channelName = 'com.n1g31.z3nf113/quick_transfer';
  static const String _peersEvent = 'com.n1g31.z3nf113/quick_transfer_peers';
  static const String _connectionEvent =
      'com.n1g31.z3nf113/quick_transfer_connection';

  /// Socket direct transfer port
  static const int transferPort = 8989;

  /// Single file chunk size (64KB)
  static const int chunkSize = 64 * 1024;

  static final QuickTransferService _instance = QuickTransferService._internal();
  factory QuickTransferService() => _instance;
  QuickTransferService._internal();

  final MethodChannel _channel = const MethodChannel(_channelName);
  final EventChannel _peersChannel = const EventChannel(_peersEvent);
  final EventChannel _connectionChannel = const EventChannel(_connectionEvent);

  Stream<List<PeerDevice>>? _peersStream;
  Stream<P2pConnectionState>? _connectionStream;

  P2pConnectionState _lastConnection = P2pConnectionState.disconnected;
  P2pConnectionState get lastConnection => _lastConnection;

  /// An ongoing disconnect is used to combine concurrent calls into a single native request.
  Future<bool>? _disconnectInFlight;

  Stream<List<PeerDevice>> get peersStream {
    _peersStream ??= _peersChannel.receiveBroadcastStream().map((event) {
      final list = (event as List?) ?? [];
      return list.map((e) => PeerDevice.fromMap(Map<String, dynamic>.from(e))).toList();
    });
    return _peersStream!;
  }

  Stream<P2pConnectionState> get connectionStream {
    _connectionStream ??= _connectionChannel.receiveBroadcastStream().map((event) {
      final m = Map<String, dynamic>.from(event as Map);
      _lastConnection = P2pConnectionState.fromMap(m);
      return _lastConnection;
    });
    return _connectionStream!;
  }

  Future<bool> isSupported() async {
    final r = await _channel.invokeMethod<bool>('isSupported');
    return r ?? false;
  }

  /// Ensure location/nearby device permissions (Android 10-12 requires precise location to see the
  /// peer device name)
  Future<bool> ensurePermission() async {
    if (Platform.isAndroid) {
      if (await _isAndroid13Plus()) {
        final st = await Permission.nearbyWifiDevices.status;
        if (!st.isGranted) {
          return (await Permission.nearbyWifiDevices.request()).isGranted;
        }
        return true;
      } else {
        final st = await Permission.locationWhenInUse.status;
        if (!st.isGranted) {
          return (await Permission.locationWhenInUse.request()).isGranted;
        }
        return true;
      }
    }
    return true;
  }

  /// Open the application settings page for users to manually enable permissions
  Future<bool> openSettings() async {
    return await openAppSettings();
  }

  int? _sdkInt;

  /// Read the real system version number (Build.VERSION.SDK_INT). The old judgment method (catching
  /// the nearbyWifiDevices constant call exception) will be misjudged as 13+ on Android 11, causing
  /// the "nearby device" permission to be incorrectly requested on lower versions, and the location
  /// permissions granted by the user will be ignored.
  Future<int> getSdkInt() async {
    _sdkInt ??= await _channel.invokeMethod<int>('getSdkInt') ?? 0;
    return _sdkInt!;
  }

  Future<bool> _isAndroid13Plus() async {
    return await getSdkInt() >= 33;
  }

  Future<String?> getDeviceName() async =>
      _channel.invokeMethod<String>('getDeviceName');

  Future<String?> getDeviceAddress() async =>
      _channel.invokeMethod<String>('getDeviceAddress');

  /// Check if system WiFi is turned on
  Future<bool> isWifiEnabled() async {
    final r = await _channel.invokeMethod<bool>('isWifiEnabled');
    return r ?? false;
  }

  Future<bool> startDiscovery() async {
    if (!await ensurePermission()) return false;
    final r = await _channel.invokeMethod<bool>('startDiscovery');
    return r ?? false;
  }

  Future<bool> stopDiscovery() async {
    final r = await _channel.invokeMethod<bool>('stopDiscovery');
    return r ?? false;
  }

  Future<List<PeerDevice>> getPeers() async {
    final r = await _channel.invokeMethod<List<dynamic>>('getPeers');
    return (r ?? [])
        .map((e) => PeerDevice.fromMap(Map<String, dynamic>.from(e)))
        .toList();
  }

  /// Connect to the specified peer. Returns true on success; throws PlatformException on failure.
  /// Note: The native intent returns bool. Do not read by String? on the Dart side, otherwise "type
  /// 'bool' is not a subtype of type 'String?' in type cast" will be triggered.
  Future<bool> connect(String address) async {
    final r = await _channel.invokeMethod<bool>('connect', {'address': address});
    return r ?? false;
  }

  /// The sender establishes a group (becomes GO) and can then listen to the ServerSocket and wait
  /// for the receiver to connect.
  Future<bool> createGroup() async {
    final r = await _channel.invokeMethod<bool>('createGroup');
    return r ?? false;
  }

  /// Disconnect the P2P group. **Impotent**, and never throw an exception to the caller.
  ///
  /// Historically, the dispose / _reset / connect pre-clear group will trigger multiple
  /// `removeGroup` in the same frame, and the framework returns to `BUSY(2)` → natively throws
  /// `DISCONNECT_FAILED` back to Dart. The uncaught PlatformException is written `runZonedGuarded`
  /// as `dart_error_*.txt` (v3.7.4 / vivo V2054A actual test), which is insensitive to users but
  /// pollutes the crash log. The essence of "disconnect" is a cleanup action: reaching the target
  /// state (no active group) means success, and failure should not bubble up.
  Future<bool> disconnect() {
    final pending = _disconnectInFlight;
    if (pending != null) return pending;
    final future = _disconnectOnce();
    _disconnectInFlight = future;
    // The cleanup is placed in whenComplete (microtask), which is guaranteed to be later than the above assignment;
    // The identical judgment prevents the callback of the "previous generation" from clearing the in-transit mark of the new generation.
    // You cannot use finally in an async function: if the entire process is completed synchronously, finally will be earlier than the assignment.
    // Let _disconnectInFlight permanently point to a completed Future.
    future.whenComplete(() {
      if (identical(_disconnectInFlight, future)) _disconnectInFlight = null;
    });
    return future;
  }

  Future<bool> _disconnectOnce() async {
    try {
      final r = await _channel.invokeMethod<bool>('disconnect').timeout(
            const Duration(milliseconds: 3500),
            // The native side has a 3-second buffer; here is another layer of buffer to prevent the cleanup action from hanging up the UI under any circumstances.
            onTimeout: () => true,
          );
      // The native side has normalized "no active group/framework busy" to true; null is also treated as disconnected.
      return r ?? true;
    } catch (_) {
      // PlatformException / MissingPluginException / The channel has been destroyed and will be swallowed.
      return false;
    }
  }

  Future<String?> getGroupOwnerAddress() async =>
      _channel.invokeMethod<String>('getGroupOwnerAddress');

  // ======================= File collection =======================

  /// Collect files/folders as a flat list (with relative paths). Folders are expanded recursively.
  Future<List<FileEntry>> collectFiles(List<String> paths) async {
    final List<FileEntry> result = [];
    for (final p in paths) {
      final type = FileSystemEntity.typeSync(p);
      if (type == FileSystemEntityType.directory) {
        final dir = Directory(p);
        await for (final f in dir.list(recursive: true)) {
          if (f is File) {
            final stat = await f.stat();
            result.add(FileEntry(
              absolutePath: f.path,
              relativePath: _relative(p, f.path),
              size: stat.size,
              mtime: stat.modified.millisecondsSinceEpoch,
            ));
          }
        }
      } else if (type == FileSystemEntityType.file) {
        final stat = await File(p).stat();
        result.add(FileEntry(
          absolutePath: p,
          relativePath: _basename(p),
          size: stat.size,
          mtime: stat.modified.millisecondsSinceEpoch,
        ));
      }
    }
    return result;
  }

  // ======================= Two-way handshake =======================

  /// Both parties click on the "Connect" UI handshake. After the socket is established, both ends
  /// send `{type:'peer_ready'}` first, and then block and wait for the other party to reply
  /// peer_ready. Only when both parties are ready will the connection handshake be considered
  /// successful and the corresponding SocketReader will be returned (subsequent transmissions will
  /// continue to reuse this reader to avoid throwing "Bad state: Stream has already been listened
  /// to." to the same single-sub socket stream for the second listen). If the cancellation callback
  /// returns true or the socket EOF (the other party cancels/disconnects), it will terminate
  /// immediately and throw an exception.
  ///
  /// The new version of the protocol no longer distinguishes between sending and receiving roles
  /// (mode has been removed): after the connection is successful, both parties can actively send
  /// and receive at any time, and are uniformly scheduled by [TransferSession].
  Future<SocketReader> doPeerReadyHandshake({
    required Socket socket,
    required Future<bool> Function() shouldCancel,
  }) async {
    final reader = SocketReader(socket);
    // Send yourself ready first
    await _writeJson(socket, {
      'type': 'peer_ready',
    });
    // Wait for the other party to be ready (up to 60s, 1s polling; socket EOF fails immediately; loop yield prevents ANR)
    final timeoutAt =
        DateTime.now().millisecondsSinceEpoch + const Duration(seconds: 60).inMilliseconds;
    while (DateTime.now().millisecondsSinceEpoch < timeoutAt) {
      if (await shouldCancel()) {
        reader.close();
        throw Exception('Connection cancelled');
      }
      final resp = await reader.readJson().timeout(
        const Duration(seconds: 1),
        onTimeout: () => null,
      );
      if (resp != null) {
        if (resp['type'] == 'peer_ready') {
          // The handshake is successful: the reader does not close and is handed over to TransferSession for continued reuse.
          return reader;
        }
      } else {
        // resp == null: readExact returns null on socket EOF/broken pipe.
        // Stop immediately and no longer idle for 60s - otherwise reading null without yield every 1s will block the main
        // isolate event loop, causing the UI to freeze for 60 seconds and then the system ANR to crash.
        reader.close();
        throw Exception('Connection lost');
      }
      // Let the event loop run in one circle to avoid CPU idling causing UI freezes
      await Future.delayed(Duration.zero);
    }
    reader.close();
    throw Exception('Timed out waiting for the other device to accept the connection');
  }

  // ======================= Sender =======================
  // The send/receive logic has been moved to [TransferSession] at the end of the file (symmetrical, both sides can send and receive).

  // ======================= Receiver =======================
  // The send/receive logic has been moved to [TransferSession] at the end of the file (symmetrical, both sides can send and receive).

  // ======================= The bottom layer of the protocol =======================

  Future<void> _writeJson(Socket socket, Map<String, dynamic> json) async {
    final bytes = utf8.encode(jsonEncode(json));
    final header = Uint8List(4)
      ..buffer.asByteData().setUint32(0, bytes.length, Endian.big);
    socket.add(header);
    socket.add(bytes);
    await socket.flush();
  }

  // ======================= Path Tools =======================

  String _relative(String root, String path) {
    final r = root.endsWith('/') ? root : '$root/';
    if (path.startsWith(r)) return path.substring(r.length);
    return _basename(path);
  }

  String _basename(String p) {
    final idx = p.lastIndexOf(Platform.pathSeparator);
    return idx >= 0 ? p.substring(idx + 1) : p;
  }

  String _dirname(String p) {
    final idx = p.lastIndexOf(Platform.pathSeparator);
    return idx >= 0 ? p.substring(0, idx) : '.';
  }

  String _join(String base, String rel) {
    if (rel.startsWith('/')) return rel;
    return base.endsWith('/') ? '$base$rel' : '$base/$rel';
  }
}

/// Subscription-based Socket byte reader: manual buffering, reads exactly n bytes. No need for
/// StreamQueue of async package, reducing dependencies. Expose the class so that the upstream can
/// reuse the same reader (Socket stream is single-sub, and the second new registration will throw
/// "Stream has already been listened to.").
class SocketReader {
  final Socket _socket;
  // Blocked queue replaces single List<int>: ① Each element is Uint8List (1 byte/element),
  // Avoid List<int> occupies 4~8 bytes per byte, causing memory expansion; ② Use offset advancement instead of
  // removeRange(0,n), eliminates O(n) header deletion stuck.
  final List<Uint8List> _chunks = [];
  int _total = 0; // Total number of bytes in buffer
  int _readOffset = 0; // Read offset of first block
  final Completer<void> _closed = Completer<void>();
  bool _done = false;
  StreamSubscription? _sub;
  bool _paused = false;

  // Backpressure level: When the buffer exceeds the high water level, the underlying socket reading is suspended (conducting TCP receiving window backpressure,
  // Let the sender's socket.flush() naturally block and stop filling data); consume below the low water level
  // Resume reading again. This is the key to fix "half-way freeze and crash when receiving large files" - otherwise _chunks will
  // Grows infinitely until OOM collapses.
  static const int _highWater = 8 * 1024 * 1024; // 8MB
  static const int _lowWater = 1 * 1024 * 1024; // 1MB

  SocketReader(this._socket) {
    _sub = _socket.listen(
      (data) {
        final Uint8List bytes = data;
        if (bytes.isNotEmpty) {
          _chunks.add(bytes);
          _total += bytes.length;
          _maybePause();
        }
        _pump();
      },
      onDone: () {
        _done = true;
        _pump();
      },
      onError: (_) {
        _done = true;
        _pump();
      },
      cancelOnError: false,
    );
  }

  void _maybePause() {
    if (!_paused && _total > _highWater) {
      _paused = true;
      _sub?.pause();
    }
  }

  void _maybeResume() {
    if (_paused && _total < _lowWater) {
      _paused = false;
      _sub?.resume();
    }
  }

  final List<_ReadCompleter> _waiters = [];

  void _pump() {
    while (_waiters.isNotEmpty) {
      final w = _waiters.removeAt(0);
      final needed = w._needed;
      if (_total >= needed) {
        final out = _readBytes(needed);
        w.complete(out);
      } else if (_done) {
        if (_total > 0) {
          final out = _readBytes(_total);
          w.complete(out);
        } else {
          w.complete(null);
        }
      } else {
        // The data is not enough, put it back in the queue and wait for next time
        _waiters.insert(0, w);
        break;
      }
    }
    _maybeResume();
  }

  /// Read exactly [n] bytes from the chunked queue (O(1) offset advance, no full copy of the entire
  /// buffer).
  Uint8List _readBytes(int n) {
    final out = Uint8List(n);
    var filled = 0;
    while (filled < n) {
      final first = _chunks.first;
      final avail = first.length - _readOffset;
      if (avail == 0) {
        _chunks.removeAt(0);
        _readOffset = 0;
        continue;
      }
      final take = (n - filled) < avail ? (n - filled) : avail;
      out.setRange(filled, filled + take, first, _readOffset);
      filled += take;
      _readOffset += take;
      _total -= take;
      if (_readOffset == first.length) {
        _chunks.removeAt(0);
        _readOffset = 0;
      }
    }
    return out;
  }

  /// Read exactly [n] bytes, return null if insufficient or the connection is closed
  Future<Uint8List?> readExact(int n) {
    if (_done && _total < n) {
      if (_total == 0) return Future.value(null);
      final out = _readBytes(_total);
      return Future.value(out);
    }
    final c = _ReadCompleter(n);
    _waiters.add(c);
    _pump();
    return c.future;
  }

  /// Read a JSON frame ([4 bytes length][UTF-8 JSON]), the connection is closed or illegal and null
  /// is returned
  Future<Map<String, dynamic>?> readJson() async {
    final lenBytes = await readExact(4);
    if (lenBytes == null) return null;
    final len = ByteData.sublistView(lenBytes).getUint32(0, Endian.big);
    final jsonBytes = await readExact(len);
    if (jsonBytes == null) return null;
    return jsonDecode(utf8.decode(jsonBytes)) as Map<String, dynamic>;
  }

  void close() {
    if (!_closed.isCompleted) _closed.complete();
  }
}

class _ReadCompleter implements Completer<Uint8List?> {
  final int _needed;
  final Completer<Uint8List?> _inner = Completer<Uint8List?>();
  _ReadCompleter(this._needed);
  @override
  void complete([FutureOr<Uint8List?>? value]) => _inner.complete(value);
  @override
  void completeError(Object error, [StackTrace? stackTrace]) =>
      _inner.completeError(error, stackTrace);
  @override
  Future<Uint8List?> get future => _inner.future;
  @override
  bool get isCompleted => _inner.isCompleted;
}

/// Peer device
class PeerDevice {
  final String address;
  final String name;
  final int status;
  const PeerDevice({
    required this.address,
    required this.name,
    required this.status,
  });
  factory PeerDevice.fromMap(Map<String, dynamic> m) => PeerDevice(
        address: m['address'] as String,
        name: (m['name'] as String?) ?? (m['address'] as String),
        status: (m['status'] as int?) ?? 0,
      );
}

/// P2P Connection status
class P2pConnectionState {
  final bool connected;
  final bool isGroupOwner;
  final String? groupOwnerAddress;
  const P2pConnectionState({
    required this.connected,
    required this.isGroupOwner,
    this.groupOwnerAddress,
  });
  factory P2pConnectionState.fromMap(Map<String, dynamic> m) => P2pConnectionState(
        connected: (m['connected'] as bool?) ?? false,
        isGroupOwner: (m['isGroupOwner'] as bool?) ?? false,
        groupOwnerAddress: m['groupOwnerAddress'] as String?,
      );
  static const disconnected = P2pConnectionState(
    connected: false,
    isGroupOwner: false,
    groupOwnerAddress: null,
  );
}

/// file manifest item
class FileEntry {
  final String absolutePath;
  final String relativePath;
  final int size;
  final int mtime;
  const FileEntry({
    required this.absolutePath,
    required this.relativePath,
    required this.size,
    required this.mtime,
  });
}

/// List seen by the recipient
class Manifest {
  final int totalBytes;
  final int totalCount;
  final List<FileEntry> files;
  const Manifest({
    required this.totalBytes,
    required this.totalCount,
    required this.files,
  });
}

/// Symmetric transfer session after the connection is established: both parties can send and
/// receive files from the other party at any time.
///
/// The single [SocketReader] is exclusively used by the receive loop of this session; [sendFiles]
/// is only responsible for writing data + waiting for the accept/reject/receive_ack response
/// transferred by the receive loop through `_pending` to avoid throwing "Stream has already been
/// listened to." to the single-sub socket stream secondary listen. Only one transmission (either
/// direction) is allowed at the same time. [sendFiles] and the receiving cycle are mutually
/// exclusive through `_transferring` to avoid response confusion caused by bidirectional
/// concurrency.
class TransferSession {
  final Socket socket;
  final SocketReader reader;
  final QuickTransferService service;
  final String saveDir;
  final Future<bool> Function(Manifest) onIncomingManifest;
  final void Function(int received, int total, String currentFile) onReceiveProgress;
  final void Function(String relativePath) onFileSaved;
  final Future<bool> Function() shouldCancel;
  final void Function(dynamic error) onError;
  final Future<void> Function(bool success) onReceiveFinished;

  TransferSession({
    required this.socket,
    required this.reader,
    required this.service,
    required this.saveDir,
    required this.onIncomingManifest,
    required this.onReceiveProgress,
    required this.onFileSaved,
    required this.shouldCancel,
    required this.onError,
    required this.onReceiveFinished,
  });

  bool _active = true;
  bool _transferring = false;
  Completer<Map<String, dynamic>?>? _pending;

  /// Persistent receive loop: read frame → dispatch. Manifest handover sub-process; accept/reject/
  /// receive_ack is the response of "local-initiated sending" and is forwarded to [sendFiles]
  /// waiting for [_pending].
  Future<void> run() async {
    try {
      while (_active) {
        final frame = await reader.readJson();
        if (frame == null) break; // Lost connection
        final type = frame['type'] as String?;
        if (type == 'manifest') {
          await _receiveOneTransfer(frame);
        } else if (type == 'accept' || type == 'reject' || type == 'receive_ack') {
          final p = _pending;
          _pending = null;
          p?.complete(frame);
        }
      }
    } catch (e) {
      onError(e);
    } finally {
      _active = false;
      _pending?.complete(null);
      _pending = null;
    }
  }

  /// Receive a transmission from the peer (manifest → file stream → drop → receive_ack). In the
  /// same execution chain as [run], the reader is exclusive until the end of this transmission and
  /// will not compete with the receiving loop.
  Future<void> _receiveOneTransfer(Map<String, dynamic> frame) async {
    _transferring = true;
    IOSink? sink;
    try {
      final totalBytes = frame['totalBytes'] as int;
      final files = (frame['files'] as List)
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      final manifest = Manifest(
        totalBytes: totalBytes,
        totalCount: frame['totalCount'] as int,
        files: files
            .map((m) => FileEntry(
                  absolutePath: '',
                  relativePath: m['relativePath'] as String,
                  size: m['size'] as int,
                  mtime: m['mtime'] as int,
                ))
            .toList(),
      );
      final accepted = await onIncomingManifest(manifest);
      if (!accepted) {
        await service._writeJson(socket, {'type': 'reject'});
        await socket.flush();
        await onReceiveFinished(false);
        return;
      }
      await service._writeJson(socket, {'type': 'accept'});
      await socket.flush();

      int received = 0;
      String? currentFile;
      int currentRemaining = 0;
      int lastEmitAt = 0;
      String lastEmitFile = '';

      // Continue reading file frames from reader until done is received
      while (true) {
        final lenBytes = await reader.readExact(4);
        if (lenBytes == null) break;
        final len = ByteData.sublistView(lenBytes).getUint32(0, Endian.big);
        final jsonBytes = await reader.readExact(len);
        if (jsonBytes == null) break;
        final map = jsonDecode(utf8.decode(jsonBytes)) as Map<String, dynamic>;
        final t = map['type'] as String;
        switch (t) {
          case 'file_start':
            currentFile = map['relativePath'] as String;
            currentRemaining = map['size'] as int;
            // Open the output file (overwrite; append will superimpose old data in the retransmission/remaining semi-finished product scenario)
            await sink?.flush();
            await sink?.close();
            sink = null;
            final outPath = service._join(saveDir, currentFile);
            final dir = Directory(service._dirname(outPath));
            if (!await dir.exists()) await dir.create(recursive: true);
            sink = File(outPath).openWrite();
            break;
          case 'file_end':
            await sink?.flush();
            await sink?.close();
            sink = null;
            onFileSaved(map['relativePath'] as String);
            currentFile = null;
            currentRemaining = 0;
            break;
          case 'done':
            await sink?.flush();
            await sink?.close();
            sink = null;
            // Key: Return ack first and then close the socket to ensure that the sender can read the ack
            // (If you close first when TCP is half-closed, the peer may terminate reading early due to EOF)
            await service._writeJson(socket, {
              'type': 'receive_ack',
              'received': received,
              'totalBytes': totalBytes,
            });
            await socket.flush();
            await onReceiveFinished(true);
            return;
          case 'reject':
            await sink?.close();
            await onReceiveFinished(false);
            return;
          case 'accept':
            break;
        }
        // File data mode: read in chunks according to chunkSize, each chunk is placed immediately and the progress is reported
        while (currentFile != null && currentRemaining > 0) {
          final toRead = currentRemaining > QuickTransferService.chunkSize
              ? QuickTransferService.chunkSize
              : currentRemaining;
          final data = await reader.readExact(toRead);
          if (data == null) break; // Connection interrupted
          sink?.add(data);
          received += data.length;
          currentRemaining -= data.length;
          final now = DateTime.now().millisecondsSinceEpoch;
          if (currentRemaining == 0 ||
              currentFile != lastEmitFile ||
              now - lastEmitAt >= 100) {
            lastEmitAt = now;
            lastEmitFile = currentFile;
            onReceiveProgress(received, totalBytes, currentFile);
          }
        }
      }
      await onReceiveFinished(false);
    } finally {
      try {
        await sink?.flush();
      } catch (_) {}
      try {
        await sink?.close();
      } catch (_) {}
      _transferring = false;
    }
  }

  /// The local end actively sends files: write manifest → wait accept/reject → write files in
  /// stream → write done → wait for receive_ack. Responses are handed over by the receive loop via
  /// [_pending].
  Future<void> sendFiles({
    required List<FileEntry> files,
    required void Function(int sent, int total, String currentFile) onProgress,
  }) async {
    if (_transferring) throw Exception('A transfer is in progress, please try again later');
    _transferring = true;
    try {
      final totalBytes = files.fold<int>(0, (s, f) => s + f.size);
      int sent = 0;
      await service._writeJson(socket, {
        'type': 'manifest',
        'totalBytes': totalBytes,
        'totalCount': files.length,
        'files': files
            .map((f) => {
                  'relativePath': f.relativePath,
                  'size': f.size,
                  'mtime': f.mtime,
                })
            .toList(),
      });

      // You must wait for the receiver to "accept/reject" before starting the transmission, otherwise the data will enter the buffer in advance.
      _pending = Completer<Map<String, dynamic>?>();
      final resp = await _pending!.future;
      if (resp == null) throw Exception('Connection lost before the receiver responded');
      if (resp['type'] == 'reject') throw Exception('The receiver declined the transfer');

      // Progress throttling: ≥100ms or callback after file switching or file reading to avoid high-frequency setState from blowing up the UI
      int lastEmitAt = 0;
      String lastEmitFile = '';
      for (final f in files) {
        if (await shouldCancel()) {
          await service._writeJson(socket, {'type': 'done', 'cancelled': true});
          return;
        }
        await service._writeJson(socket, {
          'type': 'file_start',
          'relativePath': f.relativePath,
          'size': f.size,
        });
        final file = File(f.absolutePath);
        int offset = 0;
        await for (final chunk in file.openRead()) {
          if (await shouldCancel()) {
            await service._writeJson(socket, {'type': 'done', 'cancelled': true});
            return;
          }
          socket.add(chunk);
          await socket.flush();
          offset += chunk.length;
          sent += chunk.length;
          final now = DateTime.now().millisecondsSinceEpoch;
          // Progress display upper limit = totalBytes - 1. After all data is flushed, the UI stays at
          // Nearly 100% state of "Waiting for the other party to complete receiving..."; 100% callback after receiving receive_ack.
          final displaySent = (sent < totalBytes) ? sent : totalBytes - 1;
          if (offset >= f.size ||
              f.relativePath != lastEmitFile ||
              now - lastEmitAt >= 100) {
            lastEmitAt = now;
            lastEmitFile = f.relativePath;
            onProgress(displaySent, totalBytes, f.relativePath);
          }
          if (offset % (QuickTransferService.chunkSize * 16) == 0) {
            await Future.delayed(Duration.zero);
          }
        }
        if (offset != f.size) {
          throw Exception('File size mismatch: ${f.relativePath} ($offset/${f.size})');
        }
        await service._writeJson(socket, {
          'type': 'file_end',
          'relativePath': f.relativePath,
        });
      }
      await service._writeJson(socket, {'type': 'done', 'cancelled': false});

      // Block waiting for the receiver's placement to complete ack
      _pending = Completer<Map<String, dynamic>?>();
      final ack = await _pending!.future;
      if (ack != null && ack['type'] == 'receive_ack') {
        onProgress(totalBytes, totalBytes, '');
      }
    } finally {
      _transferring = false;
    }
  }

  void dispose() {
    _active = false;
    try {
      socket.close();
    } catch (_) {}
    reader.close();
  }
}
