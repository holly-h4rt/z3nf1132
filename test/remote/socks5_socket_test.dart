import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:z3nf113/services/remote/socks5_socket.dart';

/// SOCKS5 Assistant unit test: start a minimum SOCKS5 server locally (RFC 1928/1929 subset) + echo
/// the target server, do a real handshake for [Socks5Socket.connectViaSocks5] /
/// [Socks5Socket.connectRawViaSocks5] (no mock, coverage: no authentication, username/password
/// authentication, authentication failure, CONNECT rejection, RawSocket channel).
void main() {
  group('Socks5Socket handshake', () {
    late ServerSocket target;
    late ServerSocket proxy;
    int targetPort = 0;
    int proxyPort = 0;
    String? expectedUser;
    String? expectedPass;

    /// Press RFC 1928 to handle a client connection. Authentication behavior is controlled by
    /// [expectedUser]/[expectedPass]: if it is not empty, the 0x02 method is required and the
    /// credentials are verified; if the target port of CONNECT is equal to targetPort, it will be
    /// passed to the target, otherwise REP=0x01 (general failure) will be returned.
    Future<void> _serveSocks5(Socket client) async {
      // Single subscription buffered read (Socket stream is only allowed to listen once; the same subscription is reused for forwarding in the transparent transmission stage)
      final buf = <int>[];
      final dataReady = StreamController<void>.broadcast();
      Socket? upstream;
      final sub = client.listen(
        (chunk) {
          buf.addAll(chunk);
          // After the handshake is completed (upstream has been established): new bytes in the buffer are directly transmitted transparently
          if (upstream != null && buf.isNotEmpty) {
            upstream!.add(buf.toList());
            buf.clear();
          }
          dataReady.add(null);
        },
        onDone: () {
          upstream?.destroy();
          dataReady.close();
        },
        onError: (Object _) => dataReady.close(),
      );

      Future<Uint8List> read(int n) async {
        while (buf.length < n) {
          await dataReady.stream.first
              .timeout(const Duration(seconds: 5), onTimeout: () {
            throw StateError('fake socks5 server read timeout');
          });
        }
        final out = Uint8List.fromList(buf.sublist(0, n));
        buf.removeRange(0, n);
        return out;
      }

      // 1. greeting
      final greeting = await read(2);
      expect(greeting[0], 0x05);
      final nMethods = greeting[1];
      final methods = await read(nMethods);
      final wantsAuth = expectedUser != null;
      if (wantsAuth) {
        expect(methods.contains(0x02), isTrue, reason: 'Client should provide username/password method');
        client.add([0x05, 0x02]);
        // RFC 1929: VER ULEN UNAME PLEN PASSWD
        final auth = await read(1);
        expect(auth[0], 0x01);
        final ulen = (await read(1))[0];
        final uname = utf8.decode(await read(ulen));
        final plen = (await read(1))[0];
        final pass = utf8.decode(await read(plen));
        if (uname == expectedUser && pass == expectedPass) {
          client.add([0x01, 0x00]);
        } else {
          client.add([0x01, 0x01]);
          await client.flush();
          await client.close();
          await sub.cancel();
          return;
        }
      } else {
        expect(methods.contains(0x00), isTrue, reason: 'The client should provide no authentication method');
        client.add([0x05, 0x00]);
      }

      // 2. CONNECT
      final req = await read(4);
      expect(req[0], 0x05); // VER
      expect(req[1], 0x01); // CMD = CONNECT
      final atyp = req[3];
      String host;
      if (atyp == 0x03) {
        final len = (await read(1))[0];
        host = utf8.decode(await read(len));
      } else if (atyp == 0x01) {
        final ip = await read(4);
        host = ip.join('.');
      } else {
        client.add([0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
        await client.flush();
        await sub.cancel();
        return;
      }
      final portBytes = await read(2);
      final port = (portBytes[0] << 8) | portBytes[1];

      if (port != targetPort) {
        // Target unreachable: REP=0x01
        client.add([0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
        await client.flush();
        await client.close();
        await sub.cancel();
        return;
      }

      // 3. Successful response (feel free to fill in 0 for the binding address)
      client.add([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
      await client.flush();
      // 4. Transparent transmission to the target (the domain name echo.internal can only be resolved on the "agent side" → mapped to the local echo service)
      upstream = await Socket.connect(
          host == 'echo.internal' ? '127.0.0.1' : host, port);
      upstream!.listen((data) => client.add(data), onDone: () => client.destroy());
      // Residual bytes buffered during forwarding handshake (should be empty for normal timing)
      if (buf.isNotEmpty) {
        upstream!.add(buf.toList());
        buf.clear();
      }
    }


    setUpAll(() async {
      // Target server: Send back whatever it receives (echo)
      target = await ServerSocket.bind('127.0.0.1', 0);
      targetPort = target.port;
      target.listen((sock) {
        sock.listen((data) => sock.add(data));
      });

      // Minimum SOCKS5 server
      proxy = await ServerSocket.bind('127.0.0.1', 0);
      proxyPort = proxy.port;
      proxy.listen((sock) => _serveSocks5(sock));
    });

    tearDownAll(() async {
      await target.close();
      await proxy.close();
    });

    test('No authentication: handshake + two-way sending and receiving via agent and target (Socket form)', () async {
      expectedUser = null;
      expectedPass = null;

      final sock = await Socks5Socket.connectViaSocks5(
        proxyHost: '127.0.0.1',
        proxyPort: proxyPort,
        targetHost: 'echo.internal', // Domain name form, resolved by proxy
        targetPort: targetPort,
      );

      // Upper layer subscription (if the handshake swallows the stream data, already listened will be thrown here)
      final received = <int>[];
      final done = Completer<void>();
      late final StreamSubscription<Uint8List> sub;
      sub = sock.listen((chunk) {
        received.addAll(chunk);
        if (received.length >= 5 && !done.isCompleted) done.complete();
      }, onDone: () {
        if (!done.isCompleted) done.complete();
      });

      sock.add(utf8.encode('hello'));
      await done.future.timeout(const Duration(seconds: 5));
      expect(utf8.decode(received), 'hello');
      await sub.cancel();
      sock.destroy();
    });

    test('Username/password authentication successful (RFC 1929)', () async {
      expectedUser = 'alice';
      expectedPass = 's3cret';

      final sock = await Socks5Socket.connectViaSocks5(
        proxyHost: '127.0.0.1',
        proxyPort: proxyPort,
        targetHost: 'echo.internal',
        targetPort: targetPort,
        username: 'alice',
        password: 's3cret',
      );
      sock.add(utf8.encode('auth-ok'));
      final first = await sock.first.timeout(const Duration(seconds: 5));
      expect(utf8.decode(first), 'auth-ok');
      sock.destroy();
    });

    test('Username/password authentication failed → SocketException', () async {
      expectedUser = 'alice';
      expectedPass = 's3cret';

      await expectLater(
        Socks5Socket.connectViaSocks5(
          proxyHost: '127.0.0.1',
          proxyPort: proxyPort,
          targetHost: 'echo.internal',
          targetPort: targetPort,
          username: 'alice',
          password: 'wrong',
        ),
        throwsA(isA<SocketException>()),
      );
    });

    test('Proxy response to CONNECT failed (REP=0x01) → SocketException', () async {
      expectedUser = null;
      expectedPass = null;

      await expectLater(
        Socks5Socket.connectViaSocks5(
          proxyHost: '127.0.0.1',
          proxyPort: proxyPort,
          targetHost: 'echo.internal',
          targetPort: 1, // Non-targetPort → Fake server returns REP=0x01
        ),
        throwsA(isA<SocketException>()),
      );
    });

    test('RawSocket form: handshake + original read/write transparent transmission', () async {
      expectedUser = null;
      expectedPass = null;

      final raw = await Socks5Socket.connectRawViaSocks5(
        proxyHost: '127.0.0.1',
        proxyPort: proxyPort,
        targetHost: 'echo.internal',
        targetPort: targetPort,
      );

      final received = <int>[];
      final done = Completer<void>();
      raw.listen((event) {
        if (event != RawSocketEvent.read) return;
        final chunk = raw.read();
        if (chunk != null) received.addAll(chunk);
        if (received.length >= 4 && !done.isCompleted) done.complete();
      });
      raw.write(Uint8List.fromList(utf8.encode('raw!')));
      await done.future.timeout(const Duration(seconds: 5));
      expect(utf8.decode(received), 'raw!');
      raw.close();
    });
  });
}
