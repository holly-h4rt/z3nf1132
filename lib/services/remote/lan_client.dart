import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../webdav_debug_log.dart';
import 'remote_client.dart';
import 'remote_session_recovery.dart';

/// Discovered server entry on the local network.
class LanDiscoveredServer {
  final String host;
  final int port;
  final String type; // 'FTP', 'SFTP', 'SMB', 'WebDav'
  final String name;

  /// The computer name resolved through the NetBIOS name service (null if not resolved).
  final String? hostName;

  LanDiscoveredServer({
    required this.host,
    required this.port,
    required this.type,
    required this.name,
    this.hostName,
  });
}

/// SMB host obtained by LAN scan: address + resolved host name + listable share name. [displayName]
/// falls back to IP when there is no hostname, ensuring that the old behavior remains unchanged.
class SmbDiscoveredDevice {
  final String host;
  final String? hostName;
  final List<String> shares;

  SmbDiscoveredDevice({
    required this.host,
    this.hostName,
    this.shares = const <String>[],
  });

  String get displayName =>
      (hostName != null && hostName!.isNotEmpty) ? hostName! : host;

  /// Whether a hostname different from the IP was resolved (used to determine whether to
  /// additionally display the IP subtitle).
  bool get hasHostName => hostName != null && hostName!.isNotEmpty && hostName != host;
}

/// Real SMB client backed by Android native smbj via MethodChannel.
///
/// Communication protocol:
///   1. `connect()` opens an SMB session on the native side and returns a
///      `sessionId` (UUID) which is stored on this instance.
///   2. All subsequent operations (`listDirectory`, `downloadFile`, etc.)
///      pass the `sessionId` to the native side so it can look up the
///      cached `DiskShare`.
///   3. `disconnect()` releases native resources.
///
/// Paths use forward slashes (`/`) on the Dart side and are converted to backslashes inside the
/// native helper. The first path segment is treated as the SMB share name; e.g.
/// `/Public/Movies/film.mp4` resolves to share=`Public`, path=`\Movies\film.mp4`. Identities are
/// tried sequentially when anonymous (username is empty).
///
/// Why a set of candidates is needed: Samba's anonymity implementation varies from firmware to firmware -
/// - Standard practice (NTLMSSP anonymous): submit **empty username**;
/// - `map to guest = Bad User` server: any invalid username will be mapped to the guest account;
/// - Some firmwares set the anonymous account to another name (such as `anonymous`), and only accept literal submissions.
/// The old implementation is hard-coded `guest` (see native SmbService), and encounters "the anonymous account is not called guest"
/// OpenWrt firmware will be directly rejected by STATUS_LOGON_FAILURE (2026-09-20 user feedback).
/// Press "Most Standard → Most Special" in order, and it will stop when it hits.
const List<String> kSmbAnonymousUsernames = <String>['', 'guest', 'anonymous', 'nobody'];

/// Calculate SMB The actual username sequence to be tried: only once when non-anonymous (the user
/// fills in the name).
List<String> smbUsernameAttempts(String username) {
  final trimmed = username.trim();
  if (trimmed.isNotEmpty) return <String>[trimmed];
  return kSmbAnonymousUsernames;
}

class LanClient extends RemoteClient {
  static const MethodChannel _channel = MethodChannel('com.n1g31.z3nf113/smb');

  // SMB's native downloadRange uses smbj's InputStream.skip(offset) (only updates internal
  // readOffset, does not actually transmit the skipped bytes) for random reading, and supports on-demand interval streaming.
  @override
  bool get supportsRangeRead => true;

  final String host;
  final int port;
  final String username;
  final String password;
  final String domain;

  // Per-connection SOCKS5 proxy (access SMB server in the virtual intranet).
  final String? proxyType;
  final String? proxyHost;
  final int? proxyPort;
  final String? proxyUsername;
  final String? proxyPassword;

  bool get _useProxy =>
      proxyType == 'socks5' &&
      proxyHost != null &&
      proxyHost!.isNotEmpty &&
      proxyPort != null &&
      proxyPort! > 0;

  String? _sessionId;
  bool _isConnected = false;

  /// The name of the user who was finally hit by the anonymous candidate chain (for diagnosis only;
  /// non-anonymous is the value filled in by the user).
  String? _resolvedUsername;
  String? get resolvedUsername => _resolvedUsername;

  /// Diagnostics of a recent root share enumeration (issue #55). Only `listDirectory('/')`
  /// refreshes.
  ShareEnumDiagnostics? _shareEnumDiag;

  @override
  ShareEnumDiagnostics? get shareEnumDiagnostics => _shareEnumDiag;

  LanClient({
    required this.host,
    required this.port,
    required this.username,
    required this.password,
    this.domain = '',
    this.proxyType,
    this.proxyHost,
    this.proxyPort,
    this.proxyUsername,
    this.proxyPassword,
  });

  static Future<List<String>> getLocalIps() async {
    final ips = <String>[];
    try {
      final interfaces = await NetworkInterface.list();
      for (final interface in interfaces) {
        for (final addr in interface.addresses) {
          if (addr.type == InternetAddressType.IPv4 && !addr.isLoopback) {
            ips.add(addr.address);
          }
        }
      }
    } catch (_) {}
    return ips;
  }

  /// Scan the local subnet(s) for likely file-share services. This is a TCP port-probe only; it
  /// does not actually authenticate.
  ///
  /// Network segment source: Traverse the /24 subnet of all active network cards, WLAN network card
  /// takes priority (for example, when multiple network card devices enable mobile data/VPN at the
  /// same time, selecting `localIps.first` may select the wrong network segment and the device
  /// cannot be scanned). Port detection: SMB(445) Each host tries 2 times, a single time of 500ms -
  /// the first connection including ARP resolution often exceeds 150ms (especially routers/NAS),
  /// the old version of 150ms single timeout will miss a large number of hosts; the remaining ports
  /// use a single time of 300ms. Concurrency is divided into batches according to 64 hosts to avoid
  /// filling up the socket table at once.
  ///
  /// After the detection, perform a NetBIOS name resolution ([resolveNetbiosName]) on the
  /// responding host so that the UI can display the computer name instead of only the IP.
  static Future<List<LanDiscoveredServer>> scanSubnet({
    required Function(double progress) onProgress,
    /// Limit the ports to be detected (default 445/21/22/80/8080 scan all). SMB The wizard only
    /// cares about 445. After narrowing, the serial wait of the unreachable host is reduced from
    /// ~2.2s to ~1.0s, and the scan of the entire network segment is almost halved.
    Map<int, String>? ports,
  }) async {
    final discovered = <LanDiscoveredServer>[];

    // 1) Collect the network segments to be scanned: WLAN takes priority, and other non-loopback IPv4 network segments are ignored.
    final wlanSubnets = <String>[];
    final otherSubnets = <String>[];
    try {
      final interfaces = await NetworkInterface.list();
      for (final interface in interfaces) {
        final isWlan = interface.name.toLowerCase().contains('wlan');
        for (final addr in interface.addresses) {
          if (addr.type != InternetAddressType.IPv4 || addr.isLoopback) continue;
          final parts = addr.address.split('.');
          if (parts.length < 4) continue;
          final subnet = '${parts[0]}.${parts[1]}.${parts[2]}';
          if (isWlan) {
            if (!wlanSubnets.contains(subnet)) wlanSubnets.add(subnet);
          } else if (!otherSubnets.contains(subnet) && !wlanSubnets.contains(subnet)) {
            otherSubnets.add(subnet);
          }
        }
      }
    } catch (_) {}
    final subnets = [...wlanSubnets, ...otherSubnets];
    if (subnets.isEmpty) subnets.add('192.168.1');

    // 2) SMB Put the front priority for detection
    final targetPorts = ports ??
        <int, String>{
          445: 'SMB',
          21: 'FTP',
          22: 'SFTP',
          80: 'WebDav',
          8080: 'WebDav',
        };

    const hostsPerSubnet = 254;
    const batchSize = 64;
    final totalHosts = hostsPerSubnet * subnets.length;
    var scannedCount = 0;

    for (final baseSubnet in subnets) {
      final futures = <Future<void>>[];
      for (var i = 1; i <= hostsPerSubnet; i++) {
        final ip = '$baseSubnet.$i';
        futures.add(Future(() async {
          for (final entry in targetPorts.entries) {
            final port = entry.key;
            final type = entry.value;
            // SMB Add a retry: the first connection contains ARP parsing, often exceeding the single timeout
            final ok = await _probePort(
              ip,
              port,
              timeout: Duration(milliseconds: port == 445 ? 500 : 300),
              attempts: port == 445 ? 2 : 1,
            );
            if (ok) {
              discovered.add(LanDiscoveredServer(
                host: ip,
                port: port,
                type: type,
                name: '$type Server ($ip)',
              ));
            }
          }
          scannedCount++;
          onProgress(scannedCount / totalHosts);
        }));
        // Batch current limiting: prevent 254×5 sockets from being discarded by the system at the same time
        if (futures.length >= batchSize) {
          await Future.wait(futures);
          futures.clear();
        }
      }
      if (futures.isNotEmpty) await Future.wait(futures);
    }

    // 3) Resolve NetBIOS computer names for responding hosts (only resolve responding hosts, usually < 20)
    final uniqueIps = discovered.map((d) => d.host).toSet().toList();
    final nameMap = <String, String>{};
    const nameBatch = 16;
    for (var i = 0; i < uniqueIps.length; i += nameBatch) {
      final slice = uniqueIps.sublist(
        i,
        i + nameBatch > uniqueIps.length ? uniqueIps.length : i + nameBatch,
      );
      final resolved = await Future.wait(
        slice.map((ip) => resolveNetbiosName(ip)),
      );
      for (var j = 0; j < slice.length; j++) {
        final n = resolved[j];
        if (n != null && n.isNotEmpty) nameMap[slice[j]] = n;
      }
    }

    return discovered.map((d) {
      final n = nameMap[d.host];
      return LanDiscoveredServer(
        host: d.host,
        port: d.port,
        type: d.type,
        name: n != null ? '$n (${d.host})' : '${d.type} Server (${d.host})',
        hostName: n,
      );
    }).toList();
  }

  static final Random _random = Random();

  /// Query the host's computer name through the NetBIOS name service (NBNS, UDP 137).
  ///
  /// After sending NBSTAT (Node Status Request, wildcard name `*`), parse the name table of the
  /// response: The entry with "suffix 0x00 and not a group name" is the computer name (Windows /
  /// Samba / most NAS will respond). Devices that do not support NetBIOS (some Android, Synology
  /// with NBNS disabled, etc.) do not respond and return null after timeout - the caller can just
  /// fall back to IP display.
  static Future<String?> resolveNetbiosName(
    String ip, {
    Duration timeout = const Duration(milliseconds: 500),
  }) async {
    RawDatagramSocket? sock;
    StreamSubscription<RawSocketEvent>? sub;
    try {
      final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      sock = s;

      // Group package: header(12) + wildcard name problem (NBSTAT)
      final txId = _random.nextInt(0xFFFF);
      final packet = <int>[
        (txId >> 8) & 0xFF,
        txId & 0xFF,
        0x00, 0x00, // flags: standard query
        0x00, 0x01, // QDCOUNT
        0x00, 0x00, // ANCOUNT
        0x00, 0x00, // NSCOUNT
        0x00, 0x00, // ARCOUNT
        0x20, // Name length: 32 characters (nibble encoding)
        0x43, 0x4B, // The first two nibbles of the wildcard name '*' (0x2A)
        ...List<int>.filled(30, 0x41), // The remaining 15 0x00 → 'A'
        0x00, // name terminator
        0x00, 0x21, // QTYPE = NBSTAT
        0x00, 0x01, // QCLASS = IN
      ];

      final completer = Completer<String?>();
      sub = s.listen((event) {
        if (event != RawSocketEvent.read) return;
        for (Datagram? dg = s.receive(); dg != null; dg = s.receive()) {
          if (dg.address.address != ip) continue;
          if (!completer.isCompleted) {
            completer.complete(_parseNbstatName(dg.data));
          }
          return;
        }
      });
      s.send(packet, InternetAddress(ip), 137);
      return await completer.future.timeout(timeout, onTimeout: () => null);
    } catch (_) {
      return null;
    } finally {
      final s0 = sub;
      if (s0 != null) {
        try {
          await s0.cancel();
        } catch (_) {}
      }
      try {
        sock?.close();
      } catch (_) {}
    }
  }

  /// For testing only: parse a NBSTAT response message (the real device cannot be mocked, so the
  /// parsing entry is open).
  @visibleForTesting
  static String? parseNbstatNameForTest(List<int> data) => _parseNbstatName(data);

  /// Parse NBSTAT Answer: Skip the question/answer section names and read the name list in RDATA.
  static String? _parseNbstatName(List<int> data) {
    try {
      if (data.length < 12 + 5) return null;
      final anCount = (data[6] << 8) | data[7];
      if (anCount < 1) return null;

      var o = 12;
      o = _skipDnsName(data, o); // Problem segment name
      o += 4; // QTYPE + QCLASS

      // Some Samba responses (such as OpenWrt/Kwrt) do not echo the question segment, and the answer name is directly obtained from
      // Beginning at offset 12 (the fully encoded wildcard name), answer's TYPE/CLASS immediately following is treated as
      // "Problem segment name" skips after the name. At this time answerStart is already TTL (4
      // zero bytes), followed by RDLEN (2 bytes), there is no longer a separate answer name / TYPE / CLASS field.
      // Judgment: 4 consecutive zero bytes + RDLEN do not exceed the remaining length of the message.
      final possibleRdLen = o + 6 <= data.length
          ? ((data[o + 4] << 8) | data[o + 5])
          : 0;
      final noQuestionEcho = o + 6 <= data.length &&
          data[o] == 0 && data[o + 1] == 0 &&
          data[o + 2] == 0 && data[o + 3] == 0 &&
          possibleRdLen > 0 && possibleRdLen <= data.length - o - 6;
      if (noQuestionEcho) {
        o += 4; // Skip TTL
      } else {
        o = _skipDnsName(data, o); // Answer section name
        o += 8; // TYPE(2) + CLASS(2) + TTL(4)
      }
      if (o + 2 > data.length) return null;
      final rdLength = (data[o] << 8) | data[o + 1];
      o += 2;
      if (o >= data.length) return null;
      final picked = _pickNameFromTable(data, o + 1, data[o], rdLength);
      if (picked != null) return picked;

      // Troubleshooting: When the message structure is unexpected, search the NBSTAT record header starting from the answer section
      final p = _indexOfSeq(data, const [0x00, 0x21, 0x00, 0x01], 12);
      if (p < 0) return null;
      final q = p + 4 + 4; // TYPE/CLASS + TTL
      if (q + 2 > data.length) return null;
      final rd = (data[q] << 8) | data[q + 1];
      final start = q + 2;
      if (start >= data.length) return null;
      return _pickNameFromTable(data, start + 1, data[start], rd);
    } catch (_) {
      return null;
    }
  }

  /// Skips DNS names (0xC0 packed pointers are supported) and returns the offset of the next field.
  static int _skipDnsName(List<int> data, int offset) {
    var o = offset;
    while (o < data.length) {
      final len = data[o];
      if (len == 0) return o + 1;
      if ((len & 0xC0) == 0xC0) return o + 2;
      o += 1 + len;
    }
    return o;
  }

  /// Select a computer name from the NBSTAT name list: "Suffix 0x00 unique" first, followed by
  /// "Suffix 0x20 unique".
  static String? _pickNameFromTable(
    List<int> data,
    int tableStart,
    int numNames,
    int rdLength,
  ) {
    String? fallback;
    final tableEnd = tableStart + rdLength;
    for (var i = 0; i < numNames; i++) {
      final e = tableStart + i * 18; // 15 names + 1 suffix + 2 flags each
      if (e + 18 > tableEnd || e + 18 > data.length) break;
      final suffix = data[e + 15];
      final isGroup = (data[e + 16] & 0x80) != 0;
      var name = '';
      for (var k = 0; k < 15; k++) {
        final ch = data[e + k];
        if (ch == 0 || ch == 0x20) break; // NetBIOS name is padded with spaces/0
        name += String.fromCharCode(ch);
      }
      name = name.trim();
      if (name.isEmpty || isGroup) continue;
      if (suffix == 0x00) return name;
      if (suffix == 0x20) fallback ??= name;
    }
    return fallback;
  }

  static int _indexOfSeq(List<int> data, List<int> seq, int from) {
    for (var i = from; i + seq.length <= data.length; i++) {
      var ok = true;
      for (var j = 0; j < seq.length; j++) {
        if (data[i + j] != seq[j]) {
          ok = false;
          break;
        }
      }
      if (ok) return i;
    }
    return -1;
  }

  /// TCP Port detection: Any connection within [attempts] attempts is considered open.
  static Future<bool> _probePort(
    String ip,
    int port, {
    Duration timeout = const Duration(milliseconds: 400),
    int attempts = 1,
  }) async {
    for (var i = 0; i < attempts; i++) {
      try {
        final socket = await Socket.connect(ip, port, timeout: timeout);
        socket.destroy();
        return true;
      } catch (_) {}
    }
    return false;
  }

  bool get _connected {
    return _isConnected && _sessionId != null;
  }

  String get _requireSession {
    final id = _sessionId;
    if (!_connected || id == null) {
      throw Exception('SMB session not established. Call connect() first.');
    }
    return id;
  }

  @override
  Future<void> connect() async {
    if (_connected) return;
    // When anonymous (the user name is empty), try in sequence according to the candidate chain: different firmwares have different Samba anonymous account names.
    // Trying just one will necessarily fail on some firmwares (see kSmbAnonymousUsernames comment).
    final attempts = smbUsernameAttempts(username);
    final failures = <String>[];
    for (var i = 0; i < attempts.length; i++) {
      final candidate = attempts[i];
      final bool isLast = i == attempts.length - 1;
      // Each step of the anonymous candidate chain is given a short timeout (it usually responds in seconds if authentication is rejected, and 30s is left only for the real connection to wait);
      // Non-anonymous (the user fills in an account) maintains the original behavior for 30s.
      final timeout = attempts.length > 1
          ? const Duration(seconds: 15)
          : const Duration(seconds: 30);
      try {
        final result = await _channel.invokeMethod<String>('connect', {
          'host': host,
          'port': port,
          'username': candidate,
          'password': password,
          'domain': domain,
          if (_useProxy) ...<String, Object?>{
            'proxyHost': proxyHost,
            'proxyPort': proxyPort,
            'proxyUsername': proxyUsername,
            'proxyPassword': proxyPassword,
          },
        }).timeout(timeout);
        if (result == null || result.isEmpty) {
          throw Exception('Native SMB client returned empty session id');
        }
        _sessionId = result;
        _isConnected = true;
        _resolvedUsername = candidate;
        WebdavDebugLog.log(
          '[smb] connect ok host=$host user=$candidate sid=${result.substring(0, 8)}',
        );
        if (failures.isNotEmpty) {
          // The first candidate (standard empty user name) is rejected, and the later candidates are rescued: leave a log,
          // It is convenient to locate differences such as "some firmware only recognizes anonymous/guest".
          debugPrint(
            '[Z3nF113] SMB Anonymous login candidate fallback: ${failures.join(' , ')} →'
            '"${candidate.isEmpty ? '<empty username>' : candidate}" Success',
          );
        }
        return;
      } on PlatformException catch (e) {
        _isConnected = false;
        _sessionId = null;
        final label = candidate.isEmpty ? '<empty username>' : candidate;
        failures.add('"$label"(${e.code}: ${e.message})');
        WebdavDebugLog.log('[smb] connect FAIL host=$host user=$label err=${e.code}: ${e.message}');
        if (isLast) {
          throw Exception(
            'SMB connect failed: ${e.code}: ${e.message}'
            '${attempts.length > 1 ? '(all anonymous candidates tried: ${failures.join(' | ')})' : ''}',
          );
        }
      } on TimeoutException {
        _isConnected = false;
        _sessionId = null;
        final label = candidate.isEmpty ? '<empty username>' : candidate;
        failures.add('"$label"(timeout ${timeout.inSeconds}s)');
        if (isLast) {
          throw Exception(
            'SMB connect timed out after ${timeout.inSeconds}s (host=$host:$port)'
            '${attempts.length > 1 ? '(all anonymous candidates tried: ${failures.join(' | ')})' : ''}',
          );
        }
      }
    }
    // The normal path must return or throw within the loop. This is a defensive cover.
    throw Exception('SMB connect failed (all anonymous candidates tried): ${failures.join(' | ')}');
  }

  /// Query the true status of smbj Connection in native JVM.
  ///
  /// Don't just trust [_isConnected] on the Dart side: the socket will be recycled after the
  /// application switches to the background/network switch, but the mark is still true (false
  /// connection), and the next operation will inevitably fail.
  ///
  /// ⚠️ Native `isAlive` read-only `Connection.isConnected` (pure status check, no network IO),
  /// "silent death" (recycled by the system after switching to the background / recycled by the
  /// intermediate NAT, without RST), it still returns true. Therefore, after the status layer is
  /// passed, a **real lightweight IO** (root directory = enumeration share, health session is
  /// completed in sub-seconds) counts, otherwise returning to the front desk for a physical
  /// examination will be useless to SMB.
  @override
  Future<bool> checkAlive() async {
    final id = _sessionId;
    if (!_isConnected || id == null) {
      WebdavDebugLog.log('[smb] checkAlive: dart-side disconnected (isConnected=false)');
      return false;
    }
    try {
      final alive = await _channel
          .invokeMethod<bool>('isAlive', {'sessionId': id})
          .timeout(const Duration(seconds: 5));
      if (alive != true) {
        WebdavDebugLog.log('[smb] checkAlive: native isConnected=false (session ${id.substring(0, 8)})');
        _isConnected = false;
        return false;
      }
    } catch (e) {
      // Native query failures (channel exception/session has been cleared natively) are also considered unavailable.
      WebdavDebugLog.log('[smb] checkAlive: isAlive query failed: $e');
      return false;
    }
    // Real IO detection: Failure (including timeout) will be deemed unavailable. Agree not to throw exceptions.
    //
    // ⚠️ You cannot pass `forceRefresh: true` here: forced refresh will bypass the shares enumeration TTL
    // Cache, re-run the level 3 downgrade enumeration on the native side every time you return to the front desk for physical examination (DCE/RPC → handwritten RPC
    // → Brute force port detection), the actual measurement can take 1~2 seconds; what’s worse is that it will “enter the directory” immediately after the user
    // Grab the same native session and superimpose the wait on the user operation. The purpose of detection is to determine whether the connection is still alive.
    // Hitting the cache also proves this.
    try {
      await listDirectory('/')
          .timeout(const Duration(seconds: 8));
      WebdavDebugLog.log('[smb] checkAlive: ALIVE (probe ok) session ${id.substring(0, 8)}');
      return true;
    } catch (e) {
      WebdavDebugLog.log('[smb] checkAlive: probe FAILED → dead: $e');
      _isConnected = false;
      return false;
    }
  }

  @override
  Future<void> disconnect() async {
    final id = _sessionId;
    if (id == null) {
      _isConnected = false;
      return;
    }
    try {
      await _channel.invokeMethod<bool>('disconnect', {'sessionId': id})
          .timeout(const Duration(seconds: 10));
    } catch (e) {
      debugPrint('SMB disconnect error: $e');
    } finally {
      _sessionId = null;
      _isConnected = false;
      // Enumeration diagnosis follows the session and must be cleared after disconnection to avoid reusing the previous conclusion for the next connection.
      _shareEnumDiag = null;
    }
  }

  @override
  void cancel() {
    // Set the base class flag synchronously to ensure that isCancelled in the Dart layer is visible for the upper layer safety network to judge cancellation.
    super.cancel();
    final session = _sessionId;
    if (session != null) {
      _channel.invokeMethod<void>('cancelTransfer', {'sessionId': session});
    }
  }

  @override
  void resetCancel() {
    // The base class flag must be reset, otherwise isCancelled will always be true after a cancellation.
    super.resetCancel();
    final session = _sessionId;
    if (session != null) {
      _channel.invokeMethod<void>('resetCancel', {'sessionId': session});
    }
  }

  String _normalizePath(String path) {
    if (path.isEmpty) return '/';
    if (!path.startsWith('/')) path = '/$path';
    // Collapse multiple slashes but keep leading/trailing single slashes.
    while (path.contains('//')) {
      path = path.replaceAll('//', '/');
    }
    return path;
  }

  /// Lists directory contents. For root path "/", the native side returns available SMB shares. For
  /// paths like "/{share}/...", it lists the contents within that share.
  @override
  Future<List<RemoteFileItem>> listDirectory(String path, {bool forceRefresh = false}) async {
    final session = _requireSession;
    final normalized = _normalizePath(path);

    final result = await _channel.invokeMethod<List<dynamic>>(
      'listDirectory',
      {'sessionId': session, 'path': normalized, 'forceRefresh': forceRefresh},
    ).timeout(const Duration(seconds: 30), onTimeout: () {
      WebdavDebugLog.log('[smb] list TIMEOUT(30s) path=$normalized sid=${session.substring(0, 8)}');
      throw TimeoutException('listDirectory timeout after 30s: $normalized');
    }).catchError((Object e) {
      // Key evidence collection point: Here you can see the real text when the Windows session expires
      // (For example, STATUS_USER_SESSION_DELETED - core evidence for freezing investigation).
      WebdavDebugLog.log('[smb] list FAIL path=$normalized err=$e');
      throw e;
    });

    // Root directory = shared list: Bring back the diagnosis of this round of enumeration on the native side (issue #55).
    // When the enumeration fails, the original function is to "silently return an empty list" and only write logcat - the user does not have adb.
    // The only feedback I can write is "Connected but can't see the content." The disks are placed here uniformly and exposed to the UI.
    if (normalized == '/') {
      await _refreshShareEnumDiag(session);
    }

    if (result == null) return <RemoteFileItem>[];

    final items = <RemoteFileItem>[];
    for (final entry in result) {
      if (entry is! Map) continue;
      try {
        final map = Map<String, dynamic>.from(entry);
        final name = map['name'] as String? ?? '';
        if (name.isEmpty || name == '.' || name == '..') continue;
        final itemPath = map['path'] as String? ?? '/$name';
        final isDir = map['isDirectory'] as bool? ?? false;
        final size = (map['size'] as num?)?.toInt() ?? 0;
        final modifiedMs = (map['modified'] as num?)?.toInt() ?? 0;
        items.add(RemoteFileItem(
          name: name,
          path: itemPath,
          isDirectory: isDir,
          size: size,
          modified: modifiedMs > 0
              ? DateTime.fromMillisecondsSinceEpoch(modifiedMs)
              : DateTime.now(),
        ));
      } catch (e) {
        debugPrint('SMB list entry parse error: $e');
      }
    }
    return items;
  }

  /// Retrieve the latest "shared enumeration" diagnosis on the native side and put it on disk
  /// (issue #55).
  ///
  /// When the native `listShares` three-level downgrade (DCE/RPC → legacy RPC → name detection) all
  /// fails, only `return emptyList()`, and the exception is only written to logcat; and the vast
  /// majority of users do not have adb, and no scene can be provided in the feedback. Here, the
  /// process text is converted into content that can be written to disk and uploaded with feedback.
  /// Read-only memory, no enumeration is triggered, and the overhead of repeated calls is
  /// negligible.
  Future<void> _refreshShareEnumDiag(String session) async {
    try {
      final raw = await _channel.invokeMethod<Map<dynamic, dynamic>>(
        'getShareEnumDiag',
        {'sessionId': session},
      );
      if (raw == null) return;
      final failed = raw['failed'] == true;
      final detail = (raw['diag'] as String?) ?? '';
      final cachedCount = (raw['cachedCount'] as num?)?.toInt() ?? -1;
      _shareEnumDiag = ShareEnumDiagnostics(
        failed: failed,
        detail: detail,
        cachedCount: cachedCount,
      );
      // LogAlways on failure: This type of scene only exists at the moment of the error, and the global log switch is
      // Release red line (off by default) - you will never be able to get evidence using ordinary logs (from issue #55
      // lesson). Success is still controlled by the switch, and zero writes are used normally.
      final line =
          '[smb] root shared enumeration ${failed ? 'failed' : 'succeeded'} (cache $cachedCount entries) \n$detail';
      if (failed) {
        WebdavDebugLog.logAlways(line);
      } else {
        WebdavDebugLog.log(line);
      }
    } catch (e) {
      WebdavDebugLog.log('[smb] getShareEnumDiag Failed to get diagnosis: $e');
    }
  }

  @override
  Future<void> createDirectory(String path) async {
    final session = _requireSession;
    await _channel.invokeMethod<bool>('createDirectory', {
      'sessionId': session,
      'path': _normalizePath(path),
    }).timeout(const Duration(seconds: 30));
  }

  @override
  Future<void> createFile(String path) async {
    final session = _requireSession;
    await _channel.invokeMethod<bool>('createFile', {
      'sessionId': session,
      'path': _normalizePath(path),
    }).timeout(const Duration(seconds: 30));
  }

  @override
  Future<void> delete(String path, bool isDir) async {
    final session = _requireSession;
    // SMB Deletion of files occasionally fails due to network jitter or server lock. Add retry logic.
    const maxRetries = 3;
    Exception? lastError;
    for (int attempt = 0; attempt < maxRetries; attempt++) {
      try {
        await _channel.invokeMethod<bool>('delete', {
          'sessionId': session,
          'path': _normalizePath(path),
          'isDir': isDir,
        }).timeout(const Duration(seconds: 30));
        return; // Return directly if successful
      } on PlatformException catch (e) {
        // Connection/session class failure: When the session is suspended, each internal retry will waste 30s of timeout.
        // It takes 3 times ≈ 90 seconds for the upper layer to recover. Immediately throw it up and hand it over to the upper level (_withRemoteRetry/
        // loadDirectory) to retry after reestablishing the connection, which is more transparent to users.
        if (isRemoteConnectionLostError(e)) rethrow;
        lastError = e;
        // If it is a "file does not exist" error, return directly without retrying.
        final msg = (e.message ?? '').toLowerCase();
        if (msg.contains('no such file') || msg.contains('not found') || msg.contains('does not exist')) {
          rethrow;
        }
        // Other errors (network jitter, server lock file, etc.) retry after delay
        if (attempt < maxRetries - 1) {
          await Future.delayed(Duration(milliseconds: 500 * (attempt + 1)));
        }
      } on TimeoutException {
        // The 30s timeout on the Dart side is triggered before the native smbj 60s SO timeout, which is the most common cause of session suspension.
        // The performance is the same as above: it is immediately handed over to the upper layer for reconstruction and retry, and the number of retries is not wasted internally.
        rethrow;
      }
    }
    // All retries fail, throwing the last error
    throw Exception('SMB delete failed after $maxRetries attempts: $lastError');
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    final session = _requireSession;
    await _channel.invokeMethod<bool>('rename', {
      'sessionId': session,
      'oldPath': _normalizePath(oldPath),
      'newPath': _normalizePath(newPath),
    }).timeout(const Duration(seconds: 30));
  }

  @override
  Future<void> downloadFile(
    String remotePath,
    String localPath,
    Function(double progress) onProgress,
  ) async {
    final session = _requireSession;
    final file = File(localPath);
    // Do not delete the existing target file: the native side FileOutputStream will truncate and overwrite itself when it is opened.
    // (same path, same inode). Here deleteSync will delete the streaming agent [pre-created and may have
    // The.partial that opens the read handle becomes an orphan inode - the old handle of the agent always reads empty data,
    // The performance is that the screen freezes after playing for a few seconds.
    file.parent.createSync(recursive: true);

    // Kick off the download on the native side. The native helper streams
    // the bytes to disk synchronously (from this isolate's perspective),
    // so we emulate progress by polling the file size while it grows.
    // getFileSize may take 10s+ (when the network is slow), causing streaming to time out.
    // Use a 2s timeout and skip the timeout - the progress is not updated but the data starts downloading immediately.
    final totalFuture = getFileSize(remotePath).timeout(
      const Duration(seconds: 2),
      onTimeout: () => -1,
    );

    final downloadFuture = _channel.invokeMethod<bool>('downloadFile', {
      'sessionId': session,
      'remotePath': _normalizePath(remotePath),
      'localPath': localPath,
    });

    int totalSize = -1;
    try {
      totalSize = await totalFuture;
    } catch (_) {
      totalSize = -1;
    }

    // Poll progress until the download completes.
    Timer? progressTimer;
    if (totalSize > 0) {
      progressTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        try {
          if (file.existsSync()) {
            final current = file.lengthSync();
            onProgress((current / totalSize).clamp(0.0, 0.99));
          }
        } catch (_) {}
      });
    }

    try {
      final success = await downloadFuture.timeout(
        const Duration(minutes: 30),
      );
      // When the native layer returns false due to cancellation, it will be processed as "cancelled" (rather than "transmission failed").
      if (isCancelled) throw Exception('Cancelled');
      if (success != true) {
        throw Exception('SMB download returned false');
      }
      onProgress(1.0);
    } on TimeoutException {
      throw Exception('SMB download timed out');
    } finally {
      progressTimer?.cancel();
    }
  }

  @override
  Future<void> downloadRange(String remotePath, String localPath, int startByte, int length) async {
    final session = _requireSession;
    final file = File(localPath);
    if (file.existsSync()) file.deleteSync();
    file.parent.createSync(recursive: true);

    // Call native downloadRange: only download the specified byte range in the file header, used to generate thumbnails
    // No need to poll the progress (the data volume is small, and the native layer will return after writing to the disk synchronously)
    try {
      final success = await _channel.invokeMethod<bool>('downloadRange', {
        'sessionId': session,
        'remotePath': _normalizePath(remotePath),
        'localPath': localPath,
        'startByte': startByte,
        'length': length,
      }).timeout(const Duration(minutes: 2));
      if (success != true) {
        throw Exception('SMB downloadRange returned false');
      }
    } on TimeoutException {
      throw Exception('SMB downloadRange timed out');
    }
  }

  @override
  Future<void> uploadFile(
    String localPath,
    String remotePath,
    Function(double progress) onProgress,
  ) async {
    final session = _requireSession;
    final localFile = File(localPath);
    if (!localFile.existsSync()) {
      throw Exception('Local file not found: $localPath');
    }

    final totalSize = await localFile.length();
    final uploadFuture = _channel.invokeMethod<bool>('uploadFile', {
      'sessionId': session,
      'localPath': localPath,
      'remotePath': _normalizePath(remotePath),
    });

    // Poll the "native-side maintained upload byte count" to show progress.
    // NOTE: Do not poll getFileSize(remotePath) here - it will
    // Contention for the same smbj session, possibly blocking/deadlocking the session causing the upload future to never return (stuck at 100%).
    Timer? progressTimer;
    if (totalSize > 0) {
      progressTimer = Timer.periodic(const Duration(milliseconds: 200), (_) async {
        try {
          final current = await getTransferProgress();
          if (current > 0 && current <= totalSize) {
            onProgress((current / totalSize).clamp(0.0, 0.99));
          }
        } catch (_) {}
      });
    }

    try {
      Duration timeout = const Duration(minutes: 30);
      if (totalSize > 1024 * 1024 * 1024) {
        final estimatedMinutes = (totalSize / (10 * 1024 * 1024) / 60).ceil() + 10;
        timeout = Duration(minutes: estimatedMinutes.clamp(30, 240));
      }
      final success = await uploadFuture.timeout(timeout);
      // When the native layer returns false due to cancellation, it will be processed as "cancelled" (rather than "transmission failed").
      if (isCancelled) throw Exception('Cancelled');
      if (success != true) {
        throw Exception('SMB upload returned false');
      }
      onProgress(1.0);
    } on TimeoutException {
      throw Exception('SMB upload timed out');
    } finally {
      progressTimer?.cancel();
    }
  }

  @override
  Future<String?> getStreamUrl(String remotePath) async {
    // SMB cannot expose an HTTP URL for direct streaming. The
    // RemoteStreamingService will download the file progressively and serve
    // it via the local HTTP proxy instead.
    return null;
  }

  @override
  Future<int> getFileSize(String remotePath) async {
    final session = _requireSession;
    try {
      final result = await _channel.invokeMethod<num>('getFileSize', {
        'sessionId': session,
        'remotePath': _normalizePath(remotePath),
      }).timeout(const Duration(seconds: 10));
      return result?.toInt() ?? -1;
    } catch (e) {
      debugPrint('SMB getFileSize error: $e');
      return -1;
    }
  }

  /// Returns the number of bytes written by "upload" in the current session (maintained on the
  /// native side in the uploadFile loop). Used for safe polling of upload progress: only reads the
  /// memory count of the native side and does not trigger any SMB operations, so there is no
  /// blocking/deadlock due to contention with ongoing uploads for the same session. Returns -1 if
  /// not uploaded or completed.
  Future<int> getTransferProgress() async {
    final session = _requireSession;
    try {
      final result = await _channel.invokeMethod<num>('getTransferProgress', {
        'sessionId': session,
      }).timeout(const Duration(seconds: 5));
      return result?.toInt() ?? -1;
    } catch (e) {
      debugPrint('SMB getTransferProgress error: $e');
      return -1;
    }
  }
}
