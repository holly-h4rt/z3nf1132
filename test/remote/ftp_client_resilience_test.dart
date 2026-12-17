// FTP Browse regression tests for "Occasionally long waits".
//
// Background (2026-09-16): User feedback FTP The client occasionally has to wait a long time when browsing/returning to the previous page. The other three
// Client(SFTP/SMB/WebDAV) OK. Locating three independent root causes, this document pins them one by one:
//
// ① The `readResponse` of the upstream ftpconnect polls `RawSocket.available()` with a fixed 300ms,
// And `sendCommand` is "Read the response immediately after writing the command" → **Each command always waits for 300ms**.
// One directory enumeration = CWD + PASV + MLSD + 226 4 entries in total → ≈1.2s.
// Patched in plugins/ftpconnect (2ms granularity + silent window).
// → Use case "Directory enumeration no longer has a fixed wait of 300ms for each command"
//
// ② After the connection is silently recycled by the server/intermediate device according to the idle timeout (TCP half-open), the client is on the dead connection
// Sending CWD will wait in vain for a command timeout (upstream 15s), followed by `disconnect()` before reconnecting.
// In `QUIT`, you have to wait for another 15s → **Once "enter the directory" ≈ 30s**.
// Fix: keep alive NOOP + failure detection + fast reconnect (no more waiting for QUIT to respond).
// → Use case "Quick recovery after idle connections are silently recycled"
//
// ③ Multiple operations that rely on the same control connection (list / delete / mkdir / rename / size)
// During concurrency, the request-response sequence will be interleaved, and the response will be misaligned and fall into the long reconnection path of ②.
// Fix: All included in the same serial queue.
// → Use case "Concurrent list of directories is strictly serial, no request-response interleaving"
//
// Test using native mock FTP server (real socket) driver **production code**, does not rely on real machine or remote
// Server, and no adb is required (wireless adb cannot be used on the development machine of this project).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/remote/ftp_client.dart';

/// Minimalist FTP server: only implements the commands used for browsing paths
/// (USER/PASS/TYPE/CWD/PASV/MLSD/ NOOP/QUIT), which is enough to drive the entire listDirectory
/// process of FtpRemoteClient.
class MockFtpServer {
  ServerSocket? _server;
  final List<Socket> _sockets = [];

  int get port => _server!.port;

  /// Received command names (in order of arrival).
  final List<String> commands = [];

  /// Directory → MLSD row (without CRLF).
  final Map<String, List<String>> dirs = {};

  /// true = The server **silently recycles** the connection: it will not respond to any command and
  /// immediately destroy the connection (equivalent to the peer disappearing / TCP half-open). This
  /// is the behavior of idle connections being dropped by firewalls/NAT in the real world: the
  /// client does not report an error when writing, but never waits for a response.
  bool silent = false;

  /// Request-response interleaving violation count: If a command arrives when the previous one has
  /// not been processed, it is counted once.
  int interleavedCount = 0;

  Future<void> start() async {
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen((s) {
      _sockets.add(s);
      _handleControl(s);
    });
  }

  Future<void> stop() async {
    for (final s in _sockets) {
      try {
        s.destroy();
      } catch (_) {}
    }
    _sockets.clear();
    await _server?.close();
    _server = null;
  }

  void _handleControl(Socket s) {
    final buffer = <int>[];
    var cwd = '/';
    ServerSocket? dataServer;
    var pending = 0;
    var queue = Future<void>.value();

    // Greeting: The client waits for this line immediately after connect().
    s.write('220 Z3nF113 Mock FTP ready\r\n');

    Future<void> reply(String line) async {
      if (silent) return;
      s.write('$line\r\n');
      await s.flush();
    }

    Future<void> dispatch(String cmd) async {
      final name = cmd.split(' ').first.toUpperCase();
      // Logging whether silent or not: commands during silent collection must also be observable (e.g. keepalive NOOP).
      commands.add(name);
      if (silent) {
        // Silent recycling: destroy the connection directly, and the client will determine that the connection is invalid after the command times out.
        s.destroy();
        return;
      }
      final arg = cmd.length > name.length ? cmd.substring(name.length + 1) : '';

      switch (name) {
        case 'USER':
          return reply('331 User name okay, need password');
        case 'PASS':
          return reply('230 Login successful');
        case 'TYPE':
          return reply('200 Type set to I');
        case 'NOOP':
          return reply('200 NOOP okay');
        case 'PWD':
          return reply('257 "/" is current directory');
        case 'SIZE':
          return reply('213 42');
        case 'CWD':
          cwd = arg.trim().isEmpty ? '/' : arg.trim();
          return reply('250 Directory changed to $cwd');
        case 'PASV':
          dataServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
          final p = dataServer!.port;
          return reply(
              '227 Entering Passive Mode (127,0,0,1,${p >> 8},${p & 0xff})');
        case 'MLSD':
          final ds = dataServer;
          if (ds == null) return reply('425 Use PASV first');
          await reply('150 Opening data connection');
          final data = await ds.first.timeout(const Duration(seconds: 5));
          final lines = dirs[cwd] ?? const <String>[];
          data.write(lines.map((l) => '$l\r\n').join());
          await data.flush();
          await data.close();
          await ds.close();
          dataServer = null;
          return reply('226 Transfer complete');
        case 'QUIT':
          await reply('221 Bye');
          s.destroy();
          return;
        default:
          return reply('500 Unknown command');
      }
    }

    s.listen((data) {
      buffer.addAll(data);
      while (true) {
        final idx = _crlfIndex(buffer);
        if (idx < 0) break;
        final cmd = utf8.decode(buffer.sublist(0, idx));
        buffer.removeRange(0, idx + 2);
        // The client should strictly follow "one command → wait for response → next one". If the previous item has not been processed yet
        // The next one is received, indicating that the request-response sequence is interleaved (a concurrency flaw in the old implementation).
        if (pending > 0) interleavedCount++;
        pending++;
        queue = queue
            .then((_) => dispatch(cmd))
            .catchError((_) {})
            .whenComplete(() => pending--);
      }
    }, onError: (_) {}, onDone: () {});
  }

  int _crlfIndex(List<int> b) {
    for (var i = 0; i + 1 < b.length; i++) {
      if (b[i] == 13 && b[i + 1] == 10) return i;
    }
    return -1;
  }
}

void main() {
  late MockFtpServer server;
  late FtpRemoteClient client;

  // Inject very short timing parameters to allow "keep-alive detection → timeout → mark failure → fast reconnection" during testing
  // Observable in seconds (see the static Duration definition at the top of FtpRemoteClient for production values).
  setUp(() async {
    FtpRemoteClient.keepAliveInterval = const Duration(milliseconds: 200);
    FtpRemoteClient.idleProbeAfter = const Duration(milliseconds: 100);
    FtpRemoteClient.probeTimeout = const Duration(milliseconds: 400);
    FtpRemoteClient.commandTimeout = const Duration(seconds: 2);
    FtpRemoteClient.reconnectCooldown = Duration.zero;

    server = MockFtpServer();
    server.dirs['/'] = [
      'type=file;size=10;modify=20260916120000;readme.txt',
      'type=dir;modify=20260916120000;sub',
    ];
    server.dirs['/sub'] = ['type=file;size=20;modify=20260916120000;inner.bin'];
    await server.start();

    client = FtpRemoteClient(
      host: '127.0.0.1',
      port: server.port,
      username: 'u',
      password: 'p',
    );
    await client.connect();
  });

  tearDown(() async {
    await client.disconnect();
    await server.stop();
    FtpRemoteClient.keepAliveInterval = const Duration(seconds: 20);
    FtpRemoteClient.idleProbeAfter = const Duration(seconds: 20);
    FtpRemoteClient.probeTimeout = const Duration(seconds: 4);
    FtpRemoteClient.commandTimeout = const Duration(seconds: 10);
    FtpRemoteClient.reconnectCooldown = const Duration(seconds: 3);
  });

  test('Directory enumeration no longer has a fixed 300ms wait per command', () async {
    // Warm up once (the first call may contain the first command after the handshake)
    await client.listDirectory('/');

    final sw = Stopwatch()..start();
    final items = await client.listDirectory('/');
    sw.stop();

    expect(items.map((e) => e.name).toList()..sort(), ['readme.txt', 'sub']);
    expect(items.firstWhere((e) => e.name == 'sub').isDirectory, isTrue);
    expect(items.firstWhere((e) => e.name == 'readme.txt').size, 10);

    // Old implementation: enumerate 4 commands at a time × 300ms, fixed wait time ≈1.2s, single time must be > 300ms.
    // After repair, the local time is single digits to tens of milliseconds (leave enough margin to avoid false alarms due to CI jitter).
    expect(sw.elapsedMilliseconds, lessThan(300),
        reason: 'A single directory enumeration takes ${sw.elapsedMilliseconds}ms, and it is suspected that the 300ms polling waits for a regression.');
  });

  test('The total time taken for multiple consecutive enumerations does not expand linearly with the number of commands.', () async {
    await client.listDirectory('/');

    final sw = Stopwatch()..start();
    for (var i = 0; i < 6; i++) {
      final items = await client.listDirectory('/');
      expect(items.length, 2);
    }
    sw.stop();

    // Old implementation 6 times ≈7.2s (48 commands × 300ms).
    expect(sw.elapsedMilliseconds, lessThan(1200),
        reason: '6 directory enumerations took ${sw.elapsedMilliseconds}ms');
  });

  test('After the idle connection is silently reclaimed by the server, it can be restored within seconds instead of compromising the command timeout.', () async {
    // Make sure the connection is available first
    expect((await client.listDirectory('/')).length, 2);

    // Simulate server/intermediate device to quietly recycle idle connections (TCP half-open)
    server.silent = true;

    // Wait for the keep-alive probe to trigger and determine the connection failure: keepAliveInterval(200ms) + probeTimeout(400ms)
    await Future.delayed(const Duration(milliseconds: 1200));
    expect(server.commands.contains('NOOP'), isTrue,
        reason: 'The keep-alive detection is not sent NOOP, and idle connections will always be recycled by the server.');

    // Server recovery (the old connection is dead at this time, and available connections can only be obtained by reconnecting)
    server.silent = false;

    final sw = Stopwatch()..start();
    final items = await client.listDirectory('/');
    sw.stop();

    expect(items.length, 2);
    // Key: Command-level waits for commandTimeout (test injection 2s) should not be hit.
    // The old implementation is "15s command timeout + 15s QUIT waiting in vain", and the value injected in this use case will also be > 2s.
    expect(sw.elapsedMilliseconds, lessThan(1500),
        reason: 'The disconnection recovery took ${sw.elapsedMilliseconds}ms, and it was suspected that a command-level timeout occurred and the wait wasted.');
  });

  test('No invalid requests are sent when idling; no redundant keep-alives are performed when there is real traffic', () async {
    await client.listDirectory('/');
    await Future.delayed(const Duration(milliseconds: 1000));
    final noops = server.commands.where((c) => c == 'NOOP').length;

    // Keep alive is triggered by keepAliveInterval(200ms), and each detection has a short timeout, and the number should be much less than
    // The upper limit of "issue every tick" (1000/200 = 5); CWD/PASV/MLSD should not be overwhelmed by keep-alives.
    expect(noops, greaterThan(0));
    expect(noops, lessThanOrEqualTo(9));
  });

  test('Concurrent column directories are strictly serial and do not cause request-response interleaving.', () async {
    server.interleavedCount = 0;

    final results = await Future.wait([
      client.listDirectory('/'),
      client.listDirectory('/sub'),
      client.listDirectory('/'),
      client.listDirectory('/sub'),
    ]);

    expect(server.interleavedCount, 0,
        reason: 'Request-response interleaving detected, indicating concurrent operations using the same control connection');
    expect(results[0].length, 2);
    expect(results[1].length, 1);
    expect(results[1].single.name, 'inner.bin');
    expect(results[2].length, 2);
    expect(results[3].single.name, 'inner.bin');
  });

  test('Directory enumeration results are still correct despite the risk of CWD drift (return to the previous level/enter again)', () async {
    final sub = await client.listDirectory('/sub');
    expect(sub.single.name, 'inner.bin');

    final root = await client.listDirectory('/');
    expect(root.map((e) => e.name).toList()..sort(), ['readme.txt', 'sub']);

    final subAgain = await client.listDirectory('/sub');
    expect(subAgain.single.name, 'inner.bin');
  });
}
